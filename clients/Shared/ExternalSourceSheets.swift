import SwiftUI
import LibraryCore

struct ExternalBookPreviewSheet: View {
    let entry: ExternalBookEntry
    @ObservedObject var model: AppModel
    @ObservedObject var acquisition: ExternalAcquisitionStore
    let client: SyncClient
    let defaultParentID: String
    let folderIndex: FolderIndex
    let onOpenDocument: (String) -> Void
    let onEnqueued: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedToken: String
    @State private var targetFolderID: String
    @State private var putInInbox = true
    @State private var customTitle: String
    @State private var submitting = false
    @State private var errorMessage: String?

    init(entry: ExternalBookEntry, model: AppModel, acquisition: ExternalAcquisitionStore,
         client: SyncClient, defaultParentID: String, folderIndex: FolderIndex,
         onOpenDocument: @escaping (String) -> Void, onEnqueued: @escaping () -> Void) {
        self.entry = entry
        self.model = model
        self.acquisition = acquisition
        self.client = client
        self.defaultParentID = defaultParentID
        self.folderIndex = folderIndex
        self.onOpenDocument = onOpenDocument
        self.onEnqueued = onEnqueued
        _selectedToken = State(initialValue: entry.acquisitions.first?.acquisitionToken ?? "")
        let resolvedFolder = defaultParentID == "root" ? model.rootFor(defaultParentID) : defaultParentID
        _targetFolderID = State(initialValue: resolvedFolder)
        _customTitle = State(initialValue: entry.title)
    }

    private var availableFolders: [LibraryDocument] {
        let root = model.rootFor(defaultParentID)
        return folderIndex.folders.values
            .filter { folderIndex.root(of: $0.id) == root }
            .sorted(by: LibraryDocument.folderFirst)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.title).font(.title3.weight(.semibold)).foregroundStyle(LibraryPalette.ink)
                        if !entry.byline.isEmpty {
                            Text(entry.byline).font(.callout).foregroundStyle(LibraryPalette.muted)
                        }
                        HStack(spacing: 8) {
                            if let isbn = entry.isbn, !isbn.isEmpty {
                                Text("ISBN \(isbn)").font(.caption).foregroundStyle(LibraryPalette.muted)
                            }
                            if let doi = entry.doi, !doi.isEmpty {
                                Text("DOI \(doi)").font(.caption).foregroundStyle(LibraryPalette.muted)
                            }
                        }
                    }

                    if let match = entry.inLibrary {
                        HStack {
                            Label("书库中已有同书目资料（\(match.kind.uppercased())）", systemImage: "checkmark.circle.fill")
                                .font(.callout).foregroundStyle(LibraryPalette.pine)
                            Spacer()
                            Button("直接打开") { onOpenDocument(match.objectId) }
                                .buttonStyle(InkButtonStyle())
                        }
                        .padding(12)
                        .background(LibraryPalette.selected, in: RoundedRectangle(cornerRadius: 10))
                    }

                    if let abstract = entry.abstract, !abstract.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("简介").font(.caption.weight(.semibold)).foregroundStyle(LibraryPalette.muted)
                            Text(abstract).font(.callout).foregroundStyle(LibraryPalette.ink).textSelection(.enabled)
                        }
                    }

                    if !entry.tags.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(entry.tags, id: \.self) { tag in
                                    Text(tag).font(.caption)
                                        .padding(.horizontal, 8).padding(.vertical, 4)
                                        .background(LibraryPalette.panel, in: Capsule())
                                }
                            }
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 12) {
                        Text("入库选项").font(.headline).foregroundStyle(LibraryPalette.ink)

                        if entry.acquisitions.count > 1 {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("格式").font(.caption).foregroundStyle(LibraryPalette.muted)
                                Picker("格式", selection: $selectedToken) {
                                    ForEach(entry.acquisitions) { acq in
                                        Text([acq.formatLabel, acq.formattedSize].compactMap { $0 }.joined(separator: " · "))
                                            .tag(acq.acquisitionToken)
                                    }
                                }
                                .pickerStyle(.segmented)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("书名").font(.caption).foregroundStyle(LibraryPalette.muted)
                            TextField("书名", text: $customTitle)
                                .textFieldStyle(.roundedBorder)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("目标目录").font(.caption).foregroundStyle(LibraryPalette.muted)
                            Picker("目标目录", selection: $targetFolderID) {
                                let root = model.rootFor(defaultParentID)
                                Text(model.rootTitle(root)).tag(root)
                                ForEach(availableFolders, id: \.id) { folder in
                                    Text(folderIndex.breadcrumb(folder.id, rootName: model.rootTitle)).tag(folder.id)
                                }
                            }
                            .labelsHidden()
                        }

                        Toggle("放入「待整理」（收件箱）", isOn: $putInInbox)
                    }

                    if let errorMessage {
                        Text(errorMessage).font(.callout).foregroundStyle(.red)
                    }

                    Button {
                        Task { await submit() }
                    } label: {
                        HStack {
                            if submitting { ProgressView().controlSize(.small) }
                            Text(submitting ? "正在加入拉取队列…" : "拉取到书库")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(InkButtonStyle(prominent: true))
                    .disabled(submitting || selectedToken.isEmpty)
                }
                .padding(20)
            }
            .background(LibraryPalette.paper)
            .navigationTitle("书目详情")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .frame(minWidth: 340, idealWidth: 500, minHeight: 420, idealHeight: 580)
    }

    private func submit() async {
        submitting = true
        errorMessage = nil
        defer { submitting = false }
        let root = model.rootFor(defaultParentID)
        let folderParam: String? = (targetFolderID == root || targetFolderID == "root") ? nil : targetFolderID
        let cleanTitle = customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = ExternalEnqueueRequest(
            acquisitionToken: selectedToken,
            targetParentId: folderParam,
            putInInbox: putInInbox,
            title: cleanTitle.isEmpty ? nil : cleanTitle
        )
        do {
            _ = try await acquisition.enqueue(client: client, request: req) {
                model.requestSync()
            }
            onEnqueued()
        } catch {
            errorMessage = ExternalSourceError.from(error).message
        }
    }
}

struct ExternalDownloadsSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var acquisition: ExternalAcquisitionStore
    let client: SyncClient
    let onOpenDocument: (String) -> Void
    let onLocateDocument: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    private var activeJobs: [ExternalDownloadJob] { acquisition.downloads.filter { $0.state.isActive } }
    private var historyJobs: [ExternalDownloadJob] { acquisition.downloads.filter { !$0.state.isActive } }

    var body: some View {
        NavigationStack {
            Group {
                if acquisition.downloads.isEmpty {
                    InkUnavailable(
                        title: "暂无拉取记录",
                        symbol: "arrow.down.circle",
                        message: "从外置书源拉取的 PDF 与 EPUB 任务会在这里显示进度与结果。"
                    ) { EmptyView() }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if !activeJobs.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("进行中（\(activeJobs.count)）")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(LibraryPalette.muted)
                                    ForEach(activeJobs) { job in
                                        jobRow(job)
                                    }
                                }
                            }
                            if !historyJobs.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("最近记录")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(LibraryPalette.muted)
                                    ForEach(historyJobs) { job in
                                        jobRow(job)
                                    }
                                }
                            }
                        }
                        .padding(18)
                    }
                }
            }
            .background(LibraryPalette.paper)
            .navigationTitle("拉取队列")
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Button {
                        Task { await acquisition.refreshDownloads(client: client) { model.requestSync() } }
                    } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("刷新队列")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .frame(minWidth: 340, idealWidth: 520, minHeight: 400, idealHeight: 560)
    }

    private func jobRow(_ job: ExternalDownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.displayTitle).font(.headline).lineLimit(2)
                    Text("\(job.sourceName) · \(job.format.uppercased()) · \(job.state.label)")
                        .font(.caption).foregroundStyle(LibraryPalette.muted)
                }
                Spacer(minLength: 0)
                if job.state.isActive {
                    Button("取消") {
                        Task { await acquisition.cancelDownload(id: job.id, client: client) { model.requestSync() } }
                    }
                    .buttonStyle(.bordered)
                } else if job.state == .completed, let oid = job.objectId {
                    HStack(spacing: 6) {
                        Button("打开") { onOpenDocument(oid) }.buttonStyle(.borderedProminent)
                        Button("定位") { onLocateDocument(oid) }.buttonStyle(.bordered)
                    }
                } else if job.state == .failed || job.state == .cancelled {
                    HStack(spacing: 6) {
                        if job.retryable || job.state == .cancelled {
                            Button("重试") {
                                Task { await acquisition.retryDownload(id: job.id, client: client) { model.requestSync() } }
                            }
                            .buttonStyle(.bordered)
                        }
                        Button(role: .destructive) {
                            Task { await acquisition.deleteDownload(id: job.id, client: client) }
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.bordered)
                    }
                }
            }

            if job.state.isActive {
                if let frac = job.progressFraction {
                    ProgressView(value: frac).tint(LibraryPalette.pine)
                } else {
                    ProgressView().tint(LibraryPalette.pine)
                }
                Text(job.progressSummary).font(.caption2.monospacedDigit()).foregroundStyle(LibraryPalette.muted)
            } else if job.state == .failed, let msg = job.errorMessage, !msg.isEmpty {
                Text(msg).font(.caption).foregroundStyle(.red)
            } else if job.state == .completed {
                HStack {
                    Text(job.filename).font(.caption2).foregroundStyle(LibraryPalette.muted).lineLimit(1)
                    Spacer()
                    Button("移除记录") {
                        Task { await acquisition.deleteDownload(id: job.id, client: client) }
                    }
                    .font(.caption2).foregroundStyle(LibraryPalette.muted).buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 11))
    }
}

struct ExternalSourcesManageView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var acquisition: ExternalAcquisitionStore

    @State private var adding = false
    @State private var editing: ExternalSource?
    @State private var testingID: String?
    @State private var testResults: [String: ExternalSourceTestResult] = [:]
    @State private var actionError: String?

    var body: some View {
        Group {
            if model.isLocalWorkspace || model.session == nil || model.client == nil {
                InkUnavailable(
                    title: "需要连接家庭服务器",
                    symbol: "building.columns",
                    message: "外置书源配置保存在家庭服务器上，连接服务器后即可添加或测试 OPDS 书源。"
                ) { EmptyView() }
            } else if let client = model.client {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("支持 OPDS 1.2 / 2.0 通用电子书目录（如 Calibre、Kavita、Standard Ebooks）与内置 arXiv 学术论文源。")
                                    .font(.callout).foregroundStyle(LibraryPalette.muted)
                                Text("单文件下载上限：\(ByteCountFormatter.string(fromByteCount: acquisition.maxDownloadBytes, countStyle: .file))")
                                    .font(.caption).foregroundStyle(LibraryPalette.muted)
                            }
                            Spacer()
                            Button {
                                adding = true
                            } label: {
                                Label("添加 OPDS", systemImage: "plus")
                            }
                            .buttonStyle(InkButtonStyle(prominent: true))
                        }

                        if let actionError {
                            Text(actionError).font(.callout).foregroundStyle(.red)
                        }

                        ForEach(acquisition.sources) { src in
                            sourceCard(src, client: client)
                        }
                    }
                    .padding(18)
                }
                .background(LibraryPalette.paper)
                .task { await acquisition.refreshSources(client: client) }
                .sheet(isPresented: $adding) {
                    ExternalSourceEditorSheet(
                        existing: nil,
                        secretKeyConfigured: acquisition.secretKeyConfigured,
                        client: client
                    ) {
                        adding = false
                        Task { await acquisition.refreshSources(client: client) }
                    }
                }
                .sheet(item: $editing) { src in
                    ExternalSourceEditorSheet(
                        existing: src,
                        secretKeyConfigured: acquisition.secretKeyConfigured,
                        client: client
                    ) {
                        editing = nil
                        Task { await acquisition.refreshSources(client: client) }
                    }
                }
            }
        }
        .navigationTitle("外置书源")
    }

    private func sourceCard(_ src: ExternalSource, client: SyncClient) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(src.name).font(.headline)
                        Text(src.builtin ? "内置" : src.sourceKind.displayName)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .foregroundStyle(LibraryPalette.pine)
                            .background(LibraryPalette.selected, in: Capsule())
                        if src.hasCredentials {
                            Image(systemName: "lock.fill").font(.caption2).foregroundStyle(LibraryPalette.muted)
                        }
                    }
                    Text(src.baseUrl).font(.caption).foregroundStyle(LibraryPalette.muted).lineLimit(1)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { src.enabled },
                    set: { next in
                        Task {
                            do {
                                actionError = nil
                                _ = try await client.updateExternalSource(id: src.id, ExternalSourceUpdateRequest(enabled: next))
                                await acquisition.refreshSources(client: client)
                            } catch {
                                actionError = ExternalSourceError.from(error).message
                            }
                        }
                    }
                ))
                .labelsHidden()
            }

            if let res = testResults[src.id] {
                HStack(spacing: 6) {
                    Image(systemName: res.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(res.ok ? LibraryPalette.pine : .red)
                    Text(res.ok
                         ? "\(res.protocolName) · \(res.feedTitle) · \(res.latencyMs)ms" + (res.supportsSearch ? " · 支持搜索" : " · 仅目录浏览")
                         : res.message)
                        .font(.caption)
                        .foregroundStyle(res.ok ? LibraryPalette.ink : .red)
                }
            }

            HStack(spacing: 10) {
                Button(testingID == src.id ? "测试中…" : "测试连接") {
                    Task {
                        testingID = src.id
                        defer { testingID = nil }
                        do {
                            actionError = nil
                            testResults[src.id] = try await client.testExternalSource(id: src.id)
                        } catch {
                            actionError = ExternalSourceError.from(error).message
                        }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(testingID == src.id)

                if !src.builtin {
                    Button("编辑") { editing = src }.buttonStyle(.bordered)
                    Spacer()
                    Button("删除", role: .destructive) {
                        Task {
                            do {
                                actionError = nil
                                try await client.deleteExternalSource(id: src.id)
                                await acquisition.refreshSources(client: client)
                            } catch {
                                actionError = ExternalSourceError.from(error).message
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
            .font(.callout)
        }
        .padding(14)
        .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct ExternalSourceEditorSheet: View {
    let existing: ExternalSource?
    let secretKeyConfigured: Bool
    let client: SyncClient
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var baseUrl: String
    @State private var authType: ExternalAuthType
    @State private var username = ""
    @State private var password = ""
    @State private var token = ""
    @State private var allowHttp: Bool
    @State private var defaultCategory: String
    @State private var searchUrl: String
    @State private var saving = false
    @State private var errorMessage: String?

    init(existing: ExternalSource?, secretKeyConfigured: Bool, client: SyncClient, onSaved: @escaping () -> Void) {
        self.existing = existing
        self.secretKeyConfigured = secretKeyConfigured
        self.client = client
        self.onSaved = onSaved
        _name = State(initialValue: existing?.name ?? "")
        _baseUrl = State(initialValue: existing?.baseUrl ?? "")
        _authType = State(initialValue: existing?.parsedAuthType ?? .none)
        _allowHttp = State(initialValue: existing?.options.allowHttp ?? false)
        _defaultCategory = State(initialValue: existing?.options.defaultCategory ?? "book")
        _searchUrl = State(initialValue: existing?.options.searchUrl ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("书源名称（如 Standard Ebooks / 家庭 Calibre）", text: $name)
                    TextField("OPDS 目录地址（https://...）", text: $baseUrl)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                }

                Section("认证方式") {
                    Picker("认证", selection: $authType) {
                        ForEach(ExternalAuthType.allCases, id: \.self) { t in
                            Text(t.displayName).tag(t)
                        }
                    }
                    if authType != .none && !secretKeyConfigured {
                        Text("服务端未配置 EXTERNAL_SOURCES_SECRET_KEY，保存带认证凭据的书源前需在服务器 .env 中设置该密钥。")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if authType == .basic {
                        TextField("用户名", text: $username).autocorrectionDisabled()
                        SecureField(existing?.hasCredentials == true ? "留空保持原密码" : "密码", text: $password)
                    } else if authType == .bearer {
                        SecureField(existing?.hasCredentials == true ? "留空保持原令牌" : "Bearer Token", text: $token)
                    }
                }

                Section("高级选项") {
                    Picker("默认分类", selection: $defaultCategory) {
                        Text("书籍").tag("book")
                        Text("论文").tag("paper")
                    }
                    Toggle("允许非加密 HTTP（如局域网 Calibre）", isOn: $allowHttp)
                    TextField("可选：手动搜索模板（含 {searchTerms}）", text: $searchUrl)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red).font(.callout)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(existing == nil ? "添加 OPDS 书源" : "编辑书源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") {
                        Task { await save() }
                    }
                    .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .frame(minWidth: 340, idealWidth: 480, minHeight: 420, idealHeight: 540)
    }

    private func save() async {
        saving = true
        errorMessage = nil
        defer { saving = false }
        let opts = ExternalSourceOptions(
            allowHttp: allowHttp,
            defaultCategory: defaultCategory,
            preferredFormat: "",
            searchUrl: searchUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        var creds: ExternalSourceCredentials?
        if authType == .basic && (!username.isEmpty || !password.isEmpty) {
            creds = ExternalSourceCredentials(username: username, password: password)
        } else if authType == .bearer && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            creds = ExternalSourceCredentials(token: token)
        }
        do {
            if let existing {
                _ = try await client.updateExternalSource(
                    id: existing.id,
                    ExternalSourceUpdateRequest(
                        name: name,
                        baseUrl: baseUrl,
                        authType: authType,
                        credentials: creds,
                        options: opts
                    )
                )
            } else {
                _ = try await client.createExternalSource(
                    ExternalSourceCreateRequest(
                        name: name,
                        baseUrl: baseUrl,
                        authType: authType,
                        credentials: creds,
                        options: opts
                    )
                )
            }
            onSaved()
        } catch {
            errorMessage = ExternalSourceError.from(error).message
        }
    }
}
