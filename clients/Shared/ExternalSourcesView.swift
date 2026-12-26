import SwiftUI
import Combine
import ImageIO
import LibraryCore

private func externalHeading(_ size: CGFloat) -> Font { .custom("Songti SC Bold", size: size) }

actor ExternalCoverCache {
    static let shared = ExternalCoverCache()
    private let cache = NSCache<NSString, CGImage>()

    init() { cache.totalCostLimit = 16 * 1024 * 1024 }

    func image(sourceId: String, coverToken: String, client: SyncClient) async -> CGImage? {
        let key = "\(sourceId)#\(coverToken)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let data = try? await client.fetchExternalCover(sourceId: sourceId, coverToken: coverToken),
              !Task.isCancelled,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 320,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        cache.setObject(img, forKey: key, cost: img.bytesPerRow * img.height)
        return img
    }
}

struct ExternalBreadcrumb: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let token: String?
}

@MainActor
final class ExternalAcquisitionStore: ObservableObject {
    @Published var sources: [ExternalSource] = []
    @Published var selectedSourceId: String?
    @Published var maxDownloadBytes: Int64 = 50_000_000
    @Published var secretKeyConfigured = false

    @Published var query = ""
    @Published var format: ExternalBookFormat = .all
    @Published var page: ExternalCatalogPage?
    @Published var breadcrumbs: [ExternalBreadcrumb] = []

    @Published var loadingSources = false
    @Published var loadingCatalog = false
    @Published var errorMessage: String?

    @Published var downloads: [ExternalDownloadJob] = []
    @Published var activeDownloadCount = 0
    @Published var recentlyCompleted: ExternalDownloadJob?
    @Published var enqueueingToken: String?

    private var catalogTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var knownCompletedIDs: Set<String> = []
    private var hasLoadedDownloads = false
    private weak var lastClient: SyncClient?

    var selectedSource: ExternalSource? {
        if let id = selectedSourceId, let hit = sources.first(where: { $0.id == id && $0.enabled }) {
            return hit
        }
        return sources.first(where: \.enabled) ?? sources.first
    }

    var enabledSources: [ExternalSource] { sources.filter(\.enabled) }

    func reset() {
        catalogTask?.cancel(); catalogTask = nil
        pollTask?.cancel(); pollTask = nil
        sources = []
        selectedSourceId = nil
        page = nil
        breadcrumbs = []
        errorMessage = nil
        downloads = []
        activeDownloadCount = 0
        recentlyCompleted = nil
        enqueueingToken = nil
        knownCompletedIDs = []
        hasLoadedDownloads = false
        lastClient = nil
    }

    func activeJob(for externalId: String) -> ExternalDownloadJob? {
        downloads.first { $0.externalId == externalId && $0.state.isActive }
    }

    func loadInitial(client: SyncClient, onImported: @escaping @MainActor () -> Void) async {
        if lastClient !== client {
            reset()
            lastClient = client
        }
        await refreshSources(client: client)
        await refreshDownloads(client: client, onImported: onImported)
        if page == nil, let src = selectedSource, src.enabled {
            browse(client: client, sourceId: src.id, token: nil, title: src.name, resetTrail: true)
        }
    }

    func refreshSources(client: SyncClient) async {
        loadingSources = true
        defer { loadingSources = false }
        do {
            let list = try await client.listExternalSources()
            sources = list.items
            maxDownloadBytes = list.maxDownloadBytes
            secretKeyConfigured = list.secretKeyConfigured
            if selectedSourceId == nil || !sources.contains(where: { $0.id == selectedSourceId && $0.enabled }) {
                selectedSourceId = sources.first(where: \.enabled)?.id ?? sources.first?.id
            }
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            errorMessage = ExternalSourceError.from(error).message
        }
    }

    func selectSource(_ source: ExternalSource, client: SyncClient) {
        selectedSourceId = source.id
        breadcrumbs = []
        errorMessage = nil
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            browse(client: client, sourceId: source.id, token: nil, title: source.name, resetTrail: true)
        } else {
            search(client: client)
        }
    }

    func search(client: SyncClient, pageToken: String? = nil) {
        guard let source = selectedSource else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty && pageToken == nil {
            browse(client: client, sourceId: source.id, token: nil, title: source.name, resetTrail: true)
            return
        }
        catalogTask?.cancel()
        loadingCatalog = true
        errorMessage = nil
        let fmt = format
        catalogTask = Task { [weak self] in
            defer { self?.loadingCatalog = false }
            do {
                let result = try await client.searchExternalSource(id: source.id, query: trimmed, format: fmt, pageToken: pageToken)
                guard !Task.isCancelled else { return }
                self?.page = result
                self?.breadcrumbs = []
            } catch is CancellationError {
                return
            } catch {
                self?.errorMessage = ExternalSourceError.from(error).message
            }
        }
    }

    func browse(client: SyncClient, sourceId: String, token: String?, title: String, resetTrail: Bool = false) {
        catalogTask?.cancel()
        loadingCatalog = true
        errorMessage = nil
        let fmt = format
        catalogTask = Task { [weak self] in
            defer { self?.loadingCatalog = false }
            do {
                let result = try await client.browseExternalSource(id: sourceId, browseToken: token, format: fmt)
                guard !Task.isCancelled, let self else { return }
                self.page = result
                if resetTrail {
                    self.breadcrumbs = [ExternalBreadcrumb(title: result.title.isEmpty ? title : result.title, token: nil)]
                } else if let idx = self.breadcrumbs.firstIndex(where: { $0.token == token }) {
                    self.breadcrumbs = Array(self.breadcrumbs.prefix(through: idx))
                } else {
                    self.breadcrumbs.append(ExternalBreadcrumb(title: title.isEmpty ? result.title : title, token: token))
                }
            } catch is CancellationError {
                return
            } catch {
                self?.errorMessage = ExternalSourceError.from(error).message
            }
        }
    }

    func enqueue(client: SyncClient, request: ExternalEnqueueRequest, onImported: @escaping @MainActor () -> Void) async throws -> ExternalDownloadJob {
        enqueueingToken = request.acquisitionToken
        defer { enqueueingToken = nil }
        let job = try await client.enqueueExternalDownload(request)
        if let idx = downloads.firstIndex(where: { $0.id == job.id }) {
            downloads[idx] = job
        } else {
            downloads.insert(job, at: 0)
        }
        activeDownloadCount = downloads.filter { $0.state.isActive }.count
        ensurePolling(client: client, onImported: onImported)
        return job
    }

    func refreshDownloads(client: SyncClient, onImported: @escaping @MainActor () -> Void) async {
        do {
            let list = try await client.listExternalDownloads(activeOnly: false, limit: 40)
            let newlyDone = list.items.filter { $0.state == .completed && !knownCompletedIDs.contains($0.id) }
            if hasLoadedDownloads, let latest = newlyDone.first {
                recentlyCompleted = latest
                onImported()
            }
            for item in list.items where item.state == .completed {
                knownCompletedIDs.insert(item.id)
            }
            hasLoadedDownloads = true
            downloads = list.items
            activeDownloadCount = list.activeCount
            if list.activeCount > 0 {
                ensurePolling(client: client, onImported: onImported)
            }
        } catch is CancellationError {
            return
        } catch {
            // Keep existing list on transient poll failure.
        }
    }

    func cancelDownload(id: String, client: SyncClient, onImported: @escaping @MainActor () -> Void) async {
        do {
            let updated = try await client.cancelExternalDownload(id: id)
            replaceDownload(updated)
            await refreshDownloads(client: client, onImported: onImported)
        } catch {
            errorMessage = ExternalSourceError.from(error).message
        }
    }

    func retryDownload(id: String, client: SyncClient, onImported: @escaping @MainActor () -> Void) async {
        do {
            let updated = try await client.retryExternalDownload(id: id)
            knownCompletedIDs.remove(id)
            replaceDownload(updated)
            ensurePolling(client: client, onImported: onImported)
        } catch {
            errorMessage = ExternalSourceError.from(error).message
        }
    }

    func deleteDownload(id: String, client: SyncClient) async {
        do {
            try await client.deleteExternalDownload(id: id)
            downloads.removeAll { $0.id == id }
        } catch {
            errorMessage = ExternalSourceError.from(error).message
        }
    }

    private func replaceDownload(_ job: ExternalDownloadJob) {
        if let idx = downloads.firstIndex(where: { $0.id == job.id }) {
            downloads[idx] = job
        } else {
            downloads.insert(job, at: 0)
        }
        activeDownloadCount = downloads.filter { $0.state.isActive }.count
    }

    private func ensurePolling(client: SyncClient, onImported: @escaping @MainActor () -> Void) {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            defer { self?.pollTask = nil }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
                guard let self else { return }
                await self.refreshDownloads(client: client, onImported: onImported)
                if self.activeDownloadCount == 0 {
                    return
                }
            }
        }
    }
}

struct ExternalSourcesView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var acquisition: ExternalAcquisitionStore
    let small: Bool
    let width: CGFloat
    let defaultParentID: String
    let folderIndex: FolderIndex
    let onOpenDocument: (String) -> Void
    let onLocateDocument: (String) -> Void
    let onOpenSettings: () -> Void

    @State private var previewEntry: ExternalBookEntry?
    @State private var downloadsPresented = false
    @State private var managePresented = false
    @State private var quickError: String?

    private var canUseServer: Bool {
        !model.isLocalWorkspace && model.session != nil && model.client != nil
    }

    var body: some View {
        Group {
            if !canUseServer {
                offlineState
            } else if let client = model.client {
                connectedContent(client: client)
                    .task(id: "\(model.server)#\(model.session?.sessionToken ?? "")") {
                        await acquisition.loadInitial(client: client) {
                            model.requestSync()
                        }
                    }
                    .sheet(item: $previewEntry) { entry in
                        ExternalBookPreviewSheet(
                            entry: entry,
                            model: model,
                            acquisition: acquisition,
                            client: client,
                            defaultParentID: defaultParentID,
                            folderIndex: folderIndex,
                            onOpenDocument: { id in
                                previewEntry = nil
                                onOpenDocument(id)
                            },
                            onEnqueued: {
                                previewEntry = nil
                            }
                        )
                    }
                    .sheet(isPresented: $downloadsPresented) {
                        ExternalDownloadsSheet(
                            model: model,
                            acquisition: acquisition,
                            client: client,
                            onOpenDocument: { id in
                                downloadsPresented = false
                                onOpenDocument(id)
                            },
                            onLocateDocument: { id in
                                downloadsPresented = false
                                onLocateDocument(id)
                            }
                        )
                    }
                    .sheet(isPresented: $managePresented) {
                        NavigationStack {
                            ExternalSourcesManageView(model: model, acquisition: acquisition)
                                .toolbar {
                                    ToolbarItem(placement: .confirmationAction) {
                                        Button("完成") { managePresented = false }
                                    }
                                }
                        }
                        .frame(minWidth: 340, idealWidth: 540, minHeight: 420, idealHeight: 560)
                    }
            }
        }
    }

    private var offlineState: some View {
        VStack(spacing: 16) {
            InkUnavailable(
                title: model.isLocalWorkspace ? "当前为本机离线书库" : "连接服务器后可使用找书",
                symbol: "building.columns",
                message: "外置书源检索（OPDS / arXiv）与书籍下载由家庭服务器执行，拉取完成后自动同步到 Mac 与 iPhone。"
            ) {
                HStack(spacing: 12) {
                    if model.isLocalWorkspace && model.session != nil {
                        Button("切换到已同步书库") { model.showConnectedLibrary() }
                            .buttonStyle(InkButtonStyle(prominent: true))
                    } else {
                        Button("前往连接设置") { onOpenSettings() }
                            .buttonStyle(InkButtonStyle(prominent: true))
                    }
                }
            }
        }
        .padding(.top, 40)
    }

    @ViewBuilder
    private func connectedContent(client: SyncClient) -> some View {
        VStack(alignment: .leading, spacing: small ? 14 : 18) {
            sourceBar(client: client)
            searchAndFilterBar(client: client)

            if let completed = acquisition.recentlyCompleted {
                completedBanner(completed)
            }
            if let err = quickError ?? acquisition.errorMessage {
                errorBanner(err)
            }

            if acquisition.breadcrumbs.count > 1 {
                breadcrumbBar(client: client)
            }

            if acquisition.loadingSources && acquisition.sources.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载书源…").foregroundStyle(LibraryPalette.muted)
                }
                .padding(.top, 30)
            } else if acquisition.enabledSources.isEmpty {
                InkUnavailable(
                    title: "暂无启用的外置书源",
                    symbol: "building.columns",
                    message: "你可以启用内置的 arXiv 论文源，或添加家庭 Calibre / Kavita / 公开 OPDS 目录。"
                ) {
                    Button("管理书源") { managePresented = true }
                        .buttonStyle(InkButtonStyle(prominent: true))
                }
                .padding(.top, 20)
            } else if acquisition.loadingCatalog && acquisition.page == nil {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在检索外置书源…").foregroundStyle(LibraryPalette.muted)
                }
                .padding(.top, 30)
            } else if let page = acquisition.page {
                if !page.navigation.isEmpty {
                    navigationSection(page.navigation, client: client)
                }
                if page.entries.isEmpty {
                    emptyResultsView
                } else {
                    entriesSection(page, client: client)
                }
                if page.prevToken != nil || page.nextToken != nil {
                    paginationBar(page, client: client)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sourceBar(client: SyncClient) -> some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(acquisition.enabledSources) { src in
                        let selected = acquisition.selectedSource?.id == src.id
                        Button {
                            acquisition.selectSource(src, client: client)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: src.sourceKind == .arxiv ? "doc.text.magnifyingglass" : "books.vertical")
                                    .font(.caption)
                                Text(src.name).lineLimit(1)
                            }
                            .font(.subheadline.weight(selected ? .semibold : .regular))
                            .padding(.horizontal, 13).frame(height: 36)
                            .foregroundStyle(selected ? .white : LibraryPalette.ink)
                            .background(selected ? LibraryPalette.evergreen : LibraryPalette.panel,
                                        in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Button { managePresented = true } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "slider.horizontal.3").font(.caption)
                            Text("管理书源")
                        }
                        .font(.subheadline)
                        .padding(.horizontal, 12).frame(height: 36)
                        .foregroundStyle(LibraryPalette.pine)
                        .background(LibraryPalette.panel, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            Button {
                downloadsPresented = true
                Task { await acquisition.refreshDownloads(client: client) { model.requestSync() } }
            } label: {
                HStack(spacing: 6) {
                    if acquisition.activeDownloadCount > 0 {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.circle")
                    }
                    if !small || acquisition.activeDownloadCount > 0 {
                        Text(acquisition.activeDownloadCount > 0 ? "拉取中 (\(acquisition.activeDownloadCount))" : "拉取队列")
                    }
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).frame(height: 36)
                .foregroundStyle(acquisition.activeDownloadCount > 0 ? LibraryPalette.pine : LibraryPalette.ink)
                .background(LibraryPalette.panel, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("拉取队列")
        }
    }

    private func searchAndFilterBar(client: SyncClient) -> some View {
        let placeholder = acquisition.selectedSource?.sourceKind == .arxiv
            ? "搜论文标题、作者或粘贴 arXiv 编号（如 1706.03762）"
            : "搜书名、作者或 ISBN"
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                searchBox(placeholder: placeholder, client: client)
                formatPicker(client: client)
            }
            VStack(alignment: .leading, spacing: 10) {
                searchBox(placeholder: placeholder, client: client)
                formatPicker(client: client)
            }
        }
    }

    private func searchBox(placeholder: String, client: SyncClient) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(LibraryPalette.muted)
            TextField(placeholder, text: $acquisition.query)
                .textFieldStyle(.plain)
                .foregroundStyle(LibraryPalette.ink)
                .autocorrectionDisabled()
                .onSubmit { acquisition.search(client: client) }
            if acquisition.loadingCatalog {
                ProgressView().controlSize(.small)
            }
            if !acquisition.query.isEmpty {
                Button {
                    acquisition.query = ""
                    if let src = acquisition.selectedSource {
                        acquisition.browse(client: client, sourceId: src.id, token: nil, title: src.name, resetTrail: true)
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(LibraryPalette.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
            Button("搜索") { acquisition.search(client: client) }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).frame(height: 30)
                .foregroundStyle(.white)
                .background(LibraryPalette.pine, in: RoundedRectangle(cornerRadius: 8))
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).frame(height: 42)
        .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 11))
    }

    private func formatPicker(client: SyncClient) -> some View {
        HStack(spacing: 4) {
            ForEach(ExternalBookFormat.allCases, id: \.self) { fmt in
                let selected = acquisition.format == fmt
                Button {
                    guard acquisition.format != fmt else { return }
                    acquisition.format = fmt
                    let trimmed = acquisition.query.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        acquisition.search(client: client)
                    } else if let src = acquisition.selectedSource {
                        let currentToken = acquisition.breadcrumbs.last?.token
                        let currentTitle = acquisition.breadcrumbs.last?.title ?? src.name
                        acquisition.browse(client: client, sourceId: src.id, token: currentToken, title: currentTitle, resetTrail: currentToken == nil)
                    }
                } label: {
                    Text(fmt.displayName)
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .padding(.horizontal, 11).frame(height: 32)
                        .foregroundStyle(selected ? LibraryPalette.pine : LibraryPalette.muted)
                        .background(selected ? LibraryPalette.selected : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 11))
    }

    private func breadcrumbBar(client: SyncClient) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(acquisition.breadcrumbs.enumerated()), id: \.element.id) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(LibraryPalette.muted)
                    }
                    Button(crumb.title) {
                        if let src = acquisition.selectedSource {
                            acquisition.browse(client: client, sourceId: src.id, token: crumb.token, title: crumb.title, resetTrail: idx == 0)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.callout.weight(idx == acquisition.breadcrumbs.count - 1 ? .semibold : .regular))
                    .foregroundStyle(idx == acquisition.breadcrumbs.count - 1 ? LibraryPalette.ink : LibraryPalette.pine)
                }
            }
        }
    }

    private func navigationSection(_ links: [ExternalNavLink], client: SyncClient) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(acquisition.selectedSource?.sourceKind == .arxiv ? "常用学科" : "目录分类")
                .font(.caption.weight(.semibold))
                .foregroundStyle(LibraryPalette.muted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(links) { link in
                        Button {
                            if let src = acquisition.selectedSource {
                                acquisition.browse(client: client, sourceId: src.id, token: link.browseToken, title: link.title)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(link.title).lineLimit(1)
                                if let count = link.count, count > 0 {
                                    Text("\(count)").font(.caption2).foregroundStyle(LibraryPalette.muted)
                                }
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(LibraryPalette.muted)
                            }
                            .font(.callout)
                            .padding(.horizontal, 12).frame(height: 36)
                            .foregroundStyle(LibraryPalette.ink)
                            .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func entriesSection(_ page: ExternalCatalogPage, client: SyncClient) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(page.title.isEmpty ? "结果" : page.title)
                    .font(externalHeading(small ? 18 : 22))
                    .lineLimit(1)
                Spacer()
                if let total = page.totalResults, total > page.entries.count {
                    Text("显示 \(page.entries.count) / 共 \(total) 项")
                        .font(.caption).foregroundStyle(LibraryPalette.muted)
                } else {
                    Text("\(page.entries.count) 项")
                        .font(.caption).foregroundStyle(LibraryPalette.muted)
                }
            }
            LazyVStack(spacing: 12) {
                ForEach(page.entries) { entry in
                    ExternalBookRow(
                        entry: entry,
                        sourceId: page.sourceId,
                        client: client,
                        activeJob: acquisition.activeJob(for: entry.externalId),
                        enqueueingToken: acquisition.enqueueingToken,
                        small: small,
                        onPreview: { previewEntry = entry },
                        onOpenLibrary: { onOpenDocument($0) },
                        onQuickPull: { acq in
                            Task {
                                do {
                                    quickError = nil
                                    _ = try await acquisition.enqueue(
                                        client: client,
                                        request: ExternalEnqueueRequest(
                                            acquisitionToken: acq.acquisitionToken,
                                            targetParentId: defaultParentID == "root" ? nil : defaultParentID,
                                            putInInbox: true
                                        )
                                    ) {
                                        model.requestSync()
                                    }
                                } catch {
                                    quickError = ExternalSourceError.from(error).message
                                }
                            }
                        }
                    )
                }
            }
        }
    }

    private func paginationBar(_ page: ExternalCatalogPage, client: SyncClient) -> some View {
        HStack {
            if let prev = page.prevToken {
                Button("上一页") {
                    if acquisition.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        acquisition.browse(client: client, sourceId: page.sourceId, token: prev, title: page.title)
                    } else {
                        acquisition.search(client: client, pageToken: prev)
                    }
                }
                .buttonStyle(InkButtonStyle())
            }
            Spacer()
            if let next = page.nextToken {
                Button("下一页") {
                    if acquisition.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        acquisition.browse(client: client, sourceId: page.sourceId, token: next, title: page.title)
                    } else {
                        acquisition.search(client: client, pageToken: next)
                    }
                }
                .buttonStyle(InkButtonStyle())
            }
        }
        .padding(.top, 8)
    }

    private var emptyResultsView: some View {
        InkUnavailable(
            title: "没有找到可拉取的 PDF / EPUB 书目",
            symbol: "doc.text.magnifyingglass",
            message: acquisition.format == .all
                ? "试试换一个关键词、切换书源，或浏览上方目录分类。"
                : "当前仅筛选 \(acquisition.format.displayName) 格式，可以切换为「全部」查看更多版本。"
        ) {
            if acquisition.format != .all, let client = model.client {
                Button("显示全部格式") {
                    acquisition.format = .all
                    acquisition.search(client: client)
                }
                .buttonStyle(InkButtonStyle())
            }
        }
        .padding(.top, 20)
    }

    private func completedBanner(_ job: ExternalDownloadJob) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(LibraryPalette.pine)
            Text("已拉取《\(job.displayTitle)》").font(.callout).lineLimit(1)
            Spacer(minLength: 0)
            if let objectId = job.objectId {
                Button("打开") {
                    acquisition.recentlyCompleted = nil
                    onOpenDocument(objectId)
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(LibraryPalette.pine)
                Button("查看位置") {
                    acquisition.recentlyCompleted = nil
                    onLocateDocument(objectId)
                }
                .font(.callout)
                .foregroundStyle(LibraryPalette.pine)
            }
            Button { acquisition.recentlyCompleted = nil } label: {
                Image(systemName: "xmark.circle").foregroundStyle(LibraryPalette.muted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(12)
        .background(LibraryPalette.selected, in: RoundedRectangle(cornerRadius: 11))
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.callout).foregroundStyle(LibraryPalette.ink)
            Spacer(minLength: 0)
            Button {
                quickError = nil
                acquisition.errorMessage = nil
            } label: {
                Image(systemName: "xmark.circle").foregroundStyle(LibraryPalette.muted)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 11))
    }
}

private struct ExternalBookRow: View {
    let entry: ExternalBookEntry
    let sourceId: String
    let client: SyncClient
    let activeJob: ExternalDownloadJob?
    let enqueueingToken: String?
    let small: Bool
    let onPreview: () -> Void
    let onOpenLibrary: (String) -> Void
    let onQuickPull: (ExternalAcquisition) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Button(action: onPreview) {
                HStack(alignment: .top, spacing: 14) {
                    ExternalCoverView(entry: entry, sourceId: sourceId, client: client)
                        .frame(width: small ? 52 : 62, height: small ? 76 : 90)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.title)
                            .font(.headline)
                            .foregroundStyle(LibraryPalette.ink)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if !entry.byline.isEmpty {
                            Text(entry.byline)
                                .font(.callout)
                                .foregroundStyle(LibraryPalette.muted)
                                .lineLimit(1)
                        }
                        if let abstract = entry.abstract, !abstract.isEmpty {
                            Text(abstract)
                                .font(.caption)
                                .foregroundStyle(LibraryPalette.muted)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        HStack(spacing: 6) {
                            ForEach(entry.acquisitions) { acq in
                                Text([acq.formatLabel, acq.formattedSize].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .foregroundStyle(LibraryPalette.pine)
                                    .background(LibraryPalette.selected, in: Capsule())
                            }
                            if entry.inLibrary != nil {
                                Label("已在书库", systemImage: "checkmark.circle.fill")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(LibraryPalette.pine)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            actionControl
        }
        .padding(14)
        .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 13))
    }

    @ViewBuilder
    private var actionControl: some View {
        if let job = activeJob {
            VStack(alignment: .trailing, spacing: 4) {
                if let frac = job.progressFraction {
                    ProgressView(value: frac).frame(width: 68)
                    Text("\(Int(frac * 100))%").font(.caption2.monospacedDigit()).foregroundStyle(LibraryPalette.pine)
                } else {
                    ProgressView().controlSize(.small)
                    Text(job.state.label).font(.caption2).foregroundStyle(LibraryPalette.pine)
                }
            }
            .frame(minWidth: 68)
        } else if let match = entry.inLibrary {
            Button("打开") { onOpenLibrary(match.objectId) }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).frame(height: 34)
                .foregroundStyle(LibraryPalette.pine)
                .background(LibraryPalette.selected, in: RoundedRectangle(cornerRadius: 9))
                .buttonStyle(.plain)
        } else if entry.acquisitions.count == 1, let only = entry.acquisitions.first {
            let busy = enqueueingToken == only.acquisitionToken
            Button {
                onQuickPull(only)
            } label: {
                HStack(spacing: 5) {
                    if busy { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.down.to.line") }
                    Text("拉取")
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12).frame(height: 34)
                .foregroundStyle(.white)
                .background(LibraryPalette.evergreen, in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
            .disabled(busy)
        } else if !entry.acquisitions.isEmpty {
            Menu {
                ForEach(entry.acquisitions) { acq in
                    Button("拉取 \(acq.formatLabel)" + (acq.formattedSize.map { " (\($0))" } ?? "")) {
                        onQuickPull(acq)
                    }
                }
                Divider()
                Button("查看详情并选择目录…", action: onPreview)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.to.line")
                    Text("拉取")
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12).frame(height: 34)
                .foregroundStyle(.white)
                .background(LibraryPalette.evergreen, in: RoundedRectangle(cornerRadius: 9))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        }
    }
}

private struct ExternalCoverView: View {
    let entry: ExternalBookEntry
    let sourceId: String
    let client: SyncClient
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(LibraryPalette.selected)
                    .overlay {
                        VStack(spacing: 4) {
                            Image(systemName: entry.category == "paper" ? "doc.text" : "book.closed")
                                .font(.title3)
                                .foregroundStyle(LibraryPalette.pine)
                            Text(entry.acquisitions.first?.formatLabel ?? "BOOK")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(LibraryPalette.muted)
                        }
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.black.opacity(0.08)) }
        .task(id: entry.coverToken) {
            image = nil
            guard let token = entry.coverToken, !token.isEmpty else { return }
            let loaded = await ExternalCoverCache.shared.image(sourceId: sourceId, coverToken: token, client: client)
            if !Task.isCancelled { image = loaded }
        }
    }
}
