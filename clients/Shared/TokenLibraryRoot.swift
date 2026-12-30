import SwiftUI
import Combine
import LibraryCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import PDFKit
import WebKit
import UniformTypeIdentifiers

struct LibraryExportFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Test-only launch configuration. Release builds never resolve an override;
/// Info.plist selection is restricted to separately identified verification apps.
enum LibraryVerificationConfiguration {
    static func directory(arguments: [String], bundleID: String?, infoDirectory: String?,
                          temporaryDirectory: URL, debugBuild: Bool) -> URL? {
        guard debugBuild else { return nil }
        if let index = arguments.firstIndex(of: "--verification-directory"),
           arguments.indices.contains(index + 1), arguments[index + 1].hasPrefix("/") {
            return URL(fileURLWithPath: arguments[index + 1], isDirectory: true).standardizedFileURL
        }
        let prefix = "app.tokenlibrary.verification."
        if let bundleID, bundleID.hasPrefix(prefix), bundleID.count > prefix.count,
           let infoDirectory, infoDirectory.hasPrefix("/") {
            return URL(fileURLWithPath: infoDirectory, isDirectory: true).standardizedFileURL
        }
        if bundleID == "app.tokenlibrary.verification" {
            return temporaryDirectory.appendingPathComponent("TokenLibrary-UI-verification-20260926", isDirectory: true)
        }
        return nil
    }
}

private func libraryConnectedClient(url: URL, deviceId: String) -> SyncClient {
    SyncClient(baseURL: url, deviceId: deviceId, deviceName: DeviceIdentity.name, platform: DeviceIdentity.platform)
}

@MainActor
final class AppModel: ObservableObject {
    static let defaultServerAddress = HomeServer.bundled?.address ?? "http://127.0.0.1:8080"
    let people: PeopleController
    let homeServer: HomeServer?
    var usesOnDemandMedia: Bool { client?.downloadsBodies == false }
    var connectedSyncBanner: String { usesOnDemandMedia ? "已连接，正在同步目录…" : "已连接，正在同步资料与附件…" }
    var syncFinishedBanner: String { usesOnDemandMedia ? "目录已同步。打开某一本时再下载文件。" : "资料与附件已同步。" }
    func syncIdleLine(_ at: Date) -> String {
        let time = at.formatted(date: .omitted, time: .shortened)
        return usesOnDemandMedia ? "目录已同步 · \(time)。文件在打开时下载。" : "已和服务器同步 · \(time)"
    }
    struct SourceReturnContext { let noteID:String;let sourceID:String }
    // A Debug-only isolated directory lets UI smoke tests avoid the user's library.
    private static var verificationDirectory: URL? {
        #if DEBUG
        return LibraryVerificationConfiguration.directory(arguments: ProcessInfo.processInfo.arguments,
            bundleID: Bundle.main.bundleIdentifier,
            infoDirectory: Bundle.main.object(forInfoDictionaryKey: "TokenLibraryVerificationDirectory") as? String,
            temporaryDirectory: FileManager.default.temporaryDirectory, debugBuild: true)
        #else
        return nil
        #endif
    }
    private static let defaultPreferences: UserDefaults = {
        if let directory = verificationDirectory {
            return UserDefaults(suiteName: "app.tokenlibrary.verification.\(directory.lastPathComponent)")!
        }
        return .standard
    }()
    @Published var session: LoginResult?
    fileprivate let preferences:UserDefaults
    @Published var username = "token"
    @Published var password = ""
    @Published var server = ""
    @Published var offlineAccess = false
    @Published var connectionBusy = false
    @Published private(set) var restoringSession = false
    @Published private(set) var credentialNotice: String?
    @Published var syncing = false
    @Published var connectionError: String?
    @Published private(set) var localOperationError: String?
    private var localOperationAction: String?
    @Published var pendingCount = 0
    @Published var exportPresented = false
    @Published var exportFile: LibraryExportFile?
    @Published var exportName = ""
    @Published var exportType: UTType = .plainText
    @Published var importNotice:String?
    private var connectionTask: Task<Void, Never>?
    private var connectionRunID: UUID?
    private var sessionRestoreTask: Task<Void, Never>?
    private var sessionRestoreID: UUID?
    private var syncTask: Task<Void, Never>?
    private var syncRequested = false
    private var syncRunID: UUID?
    let deviceId:String
    private(set) var shelfRevision = 0
    @Published var documents: [LibraryDocument] = [] {
        didSet { shelfRevision &+= 1 }
    }
    @Published var libraryInventory:LegacyLibraryInventory?
    @Published var epubRequest: EPUBSourceRequest?
    var epubPreview: CatalogExcerpt? {
        if case .excerpt(let excerpt) = epubRequest?.target { return excerpt }
        return nil
    }
    @Published var sourceReturnContext:SourceReturnContext?
    @Published var selectedId: String? {
        didSet {
            if oldValue != selectedId { openRun = UUID(); openProgress = nil; openDownloadError = nil }
            if epubRequest?.sourceID != selectedId { epubRequest = nil }
            if sourceReturnContext?.sourceID != selectedId { sourceReturnContext=nil }
            selectedPage=nil;pdfNavigationRequest=nil
            navigationSearch=""
        }
    }
    @Published var query = "" { didSet { updateSearch() } }
    @Published var searchPresented = false
    @Published var searchResults:[LibrarySearchHit]=[]
    @Published private(set) var searchRevision = 0
    @Published var openDownloadError: String?
    @Published var openProgress: Double?
    @Published var shelfDownloads: Set<String> = []
    private var openRun = UUID()
    @Published var searching=false
    @Published var searchCoverage:LibrarySearchCoverage?
    private var coverageRevision: Int?
    @Published var navigationSearch=""
    private var searchTask:Task<Void,Never>?
    @Published var renameTarget: LibraryDocument?
    @Published var moveTarget:LibraryDocument?
    @Published var renameDraft = ""
    @Published var banner = "" { didSet { bannerIsConnectionStatus=false } }
    private var bannerIsConnectionStatus=false
    var libraryNotice: String? { bannerIsConnectionStatus || banner.isEmpty ? nil : banner }
    @Published var currentFolder = "root" {
        didSet { preferences.set(currentFolder, forKey: "library.lastFolder") }
    }
    @Published var folderName = "资料库"
    var folderPins: [String] {
        get { preferences.stringArray(forKey: "folderPins." + store.root.standardizedFileURL.path) ?? [] }
        set {
            objectWillChange.send()
            preferences.set(newValue, forKey: "folderPins." + store.root.standardizedFileURL.path)
        }
    }

    func toggleFolderPin(_ id: String) {
        if folderPins.contains(id) { folderPins = folderPins.filter { $0 != id } }
        else { folderPins = [id] + folderPins }
    }

    @discardableResult
    func visitDirectory(_ id: String) -> Bool {
        if savedRoots.contains(id) {
            query = ""
            searchPresented = false
            selectedId = nil
            currentFolder = id
            folderName = rootTitle(id)
            return true
        }
        guard let doc = documents.first(where: { $0.id == id }) else { return false }
        return openFolder(doc)
    }

    @Published var store: DocumentStore {
        didSet {
            // Reopening the same server library during login must keep its local error.
            if oldValue.root.standardizedFileURL != store.root.standardizedFileURL {
                people.lock()
                dismissLocalOperationError()
                trashError = nil
                purgingTrash = false
                libraryStamp = nil
            }
        }
    }
    @Published var purgingTrash = false
    @Published var trashError: String?
    let workspaces: LibraryWorkspaceManager
    let localStore: DocumentStore
    let sessionVault: SessionVault
    private let credentials: any SessionCredentialStore
    let homeLogin: HomeLogin?
    private var attemptedHomeLogin = false
    private let makeClient: @Sendable (URL, String) -> SyncClient
    @Published var isLocalWorkspace = true
    @Published var selectedPage: Int?
    @Published private(set) var pdfNavigationRequest: PDFReadingNavigation?
    @Published var lastSyncAt: Date?
    @Published var importedID: String?
    let appearanceStore:AppearanceStore
    var client: SyncClient?
    @Published var appearance: AppearanceStyle

    init(directory explicitDirectory:URL?=nil,preferences suppliedPreferences:UserDefaults?=nil,restoreSavedSession:Bool=true,
         credentials: (any SessionCredentialStore)? = nil,
         homeServer: HomeServer? = HomeServer.bundled,
         homeLogin: HomeLogin? = HomeLogin.current(),
         makeClient: @escaping @Sendable (URL, String) -> SyncClient = { libraryConnectedClient(url: $0, deviceId: $1) }) throws {
        let preferences=suppliedPreferences ?? Self.defaultPreferences
        self.preferences=preferences
        people = PeopleController(preferences: preferences)
        appearanceStore=AppearanceStore(defaults:preferences)
        self.homeLogin = Self.verificationDirectory == nil ? homeLogin : nil
        username=self.homeLogin?.username ?? preferences.string(forKey:"connection.username") ?? "token"
        let savedServer=preferences.string(forKey:"connection.server") ?? ""
        self.homeServer = homeServer
        server = homeServer?.address ?? (savedServer.isEmpty ? Self.defaultServerAddress : savedServer)
        deviceId=preferences.string(forKey:"connection.deviceId") ?? UUID().uuidString.lowercased()
        preferences.set(deviceId,forKey:"connection.deviceId")
        let directory = explicitDirectory ?? Self.verificationDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenLibrary", isDirectory: true)
        workspaces = LibraryWorkspaceManager(baseDirectory: directory)
        // Keep the old database and its unsent queue accessible in place.
        let hasLegacyStore=FileManager.default.fileExists(atPath:directory.appendingPathComponent("library.sqlite").path)
        localStore = hasLegacyStore
            ? try DocumentStore(directory: directory) : try workspaces.localStore()
        store = localStore
        sessionVault = SessionVault(service: Self.verificationDirectory.map { "TokenLibrary.verification.\($0.lastPathComponent)" } ?? "TokenLibrary.sessions")
        self.credentials = credentials ?? AsyncSessionVault(vault: sessionVault)
        self.makeClient = makeClient
        appearance = appearanceStore.style
        currentFolder = DemoLibrary.rootId
        if hasLegacyStore,let root=preferences.string(forKey:"connection.rootId"),root != DemoLibrary.rootId {
            do {
                let oldServer=preferences.string(forKey:"connection.server").flatMap { $0.isEmpty ? nil : $0 }
                let oldLibrary=preferences.string(forKey:"connection.libraryId").flatMap { $0.isEmpty ? nil : $0 }
                try localStore.registerLegacyLibraryRoot(rootID:root,server:oldServer,libraryID:oldLibrary)
            } catch { reportLocal("恢复旧资料目录",error:error) }
        }
        // Existing local files do not skip login. A saved connection opens its own library.
        if restoreSavedSession,let url = try? ServerAddress.normalize(savedServer) {
            if let libraryId = preferences.string(forKey: "connection.libraryId"),
               let rootId = preferences.string(forKey: "connection.rootId") {
                store = try workspaces.store(server:url,libraryId:libraryId)
                try store.bindWorkspace(server:url.absoluteString,libraryId:libraryId,rootId:rootId)
                isLocalWorkspace = false
                currentFolder = rootId
                offlineAccess = true
            }
        }
        reload()
        if self.homeLogin != nil && preferences.bool(forKey: HomeLogin.signedOutKey) {
            return
        }
        if restoreSavedSession, let url = try? ServerAddress.normalize(savedServer) {
            if let homeServer, !homeServer.permits(url) {
                // Leave the previous workspace and its pending edits intact. A new
                // login gets a separate store, scoped by origin and library ID.
                offlineAccess = false
                setConnectionBanner("已切换到家庭网络。旧书库可离线查看，不会自动上传到家庭书库。")
                tryHomeLogin()
            } else { restoreSession(from: url) }
        } else if restoreSavedSession { tryHomeLogin() }
    }

    private func tryHomeLogin() {
        guard let homeLogin, !attemptedHomeLogin, !connectionBusy, session == nil,
              !preferences.bool(forKey: HomeLogin.signedOutKey),
              (try? connectionURL()) == homeLogin.server else { return }
        attemptedHomeLogin = true
        beginLogin()
    }

    private func cancelSessionRestore() {
        sessionRestoreID = nil; sessionRestoreTask?.cancel(); sessionRestoreTask = nil
        restoringSession = false; credentialNotice = nil
    }

    private func restoreSession(from url: URL) {
        let id = UUID(), originalStore = store, access = credentials
        sessionRestoreID = id; restoringSession = true
        credentialNotice = "正在恢复安全登录信息；本机资料可以继续使用。若系统请求授权，可处理提示或保持离线。"
        sessionRestoreTask = Task { [weak self] in
            let result: Result<SavedLibrarySession?, Error>
            do { result = .success(try await access.load(server: url)) }
            catch { result = .failure(error) }
            guard let self, self.sessionRestoreID == id else { return }
            defer { self.sessionRestoreID = nil; self.sessionRestoreTask = nil; self.restoringSession = false; self.credentialNotice = nil }
            guard !Task.isCancelled, self.store === originalStore, self.session == nil,
                  (try? ServerAddress.normalize(self.server)) == url else { return }
            do {
                guard let saved = try result.get() else { self.tryHomeLogin(); return }
                let workspace = try self.workspaces.store(server: url, libraryId: saved.login.libraryId)
                try workspace.bindWorkspace(server: url.absoluteString, libraryId: saved.login.libraryId, rootId: saved.login.rootId)
                let c = self.makeClient(url, self.deviceId); c.restoreSession(saved.login)
                // Preserve navigation and unsent edits made while the system was
                // deciding whether this process may read the saved session.
                if workspace.root.standardizedFileURL != originalStore.root.standardizedFileURL {
                    self.store = workspace; self.currentFolder = saved.login.rootId; self.selectedId = nil
                }
                self.session = saved.login; self.client = c; self.username = saved.username
                self.isLocalWorkspace = false; self.offlineAccess = true
                self.reload(); self.requestSync()
            } catch { self.connectionError = "无法恢复安全登录信息：\(error.localizedDescription)\n本机资料和待提交修改已保留，可以继续离线使用或重新连接。" }
        }
    }

    func catalogChanged() { reload(); requestSync() }

    func setShelfColor(_ document: LibraryDocument, _ hex: String) {
        do {
            _ = try store.setShelfColor(id: document.id, hex: hex)
            catalogChanged()
        } catch {
            reportLocal("设置颜色", error: error)
        }
    }

    func toggleFavorite(_ document: LibraryDocument) {
        let latest = (try? store.loadDocument(id: document.id)) ?? document
        guard !latest.catalog.archived else { return }
        let next = !latest.catalog.isFavorite
        do {
            _ = try store.updateCatalog(id: document.id) { $0.favorite = next ? true : nil }
            catalogChanged()
        } catch {
            reportLocal(next ? "收藏" : "取消收藏", error: error)
        }
    }

    func toggleReadingQueue(_ document: LibraryDocument) {
        let latest = (try? store.loadDocument(id: document.id)) ?? document
        guard !latest.catalog.archived else { return }
        let queued = latest.catalog.readingStatus == .toRead && latest.catalog.wantToRead == true
        do {
            _ = try store.updateCatalog(id: document.id) {
                if queued {
                    $0.wantToRead = nil
                } else {
                    $0.readingStatus = .toRead
                    $0.wantToRead = true
                }
            }
            catalogChanged()
        } catch {
            reportLocal(queued ? "移出阅读队列" : "加入阅读队列", error: error)
        }
    }

    func downloadBookToDevice(_ document: LibraryDocument) {
        guard let client, !isLocalWorkspace, shelfDownloads.insert(document.id).inserted else { return }
        let activeStore = store
        Task {
            defer {
                if activeStore === store { shelfDownloads.remove(document.id) }
            }
            do {
                _ = try await client.downloadOpenedDocument(document, store: activeStore)
                guard activeStore === store, let doc = try activeStore.loadDocument(id: document.id),
                      let i = documents.firstIndex(where: { $0.id == document.id }) else { return }
                documents[i] = doc
                // Indexing is optional. A searchable-text failure does not undo a verified download.
                _ = await Task.detached(priority: .utility) { try? activeStore.readerPages(for: doc).count }.value
            } catch {
                if activeStore === store { reportLocal("下载图书", error: error) }
            }
        }
    }

    /// Typing saves to SQLite immediately. Refreshing the shelf and starting a
    /// sync wait until the keystrokes pause, so each character does not rebuild
    /// the whole library on the main thread.
    private var editorSyncTask: Task<Void, Never>?
    func noteEditorAutosave(documentID: String? = nil) {
        editorSyncTask?.cancel()
        let editedStore = store
        let editedID = documentID ?? selectedId
        editorSyncTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            if let editedID {
                await Task.detached(priority: .utility) {
                    try? editedStore.refreshSearchIndex(id: editedID)
                }.value
            }
            guard !Task.isCancelled else { return }
            if client == nil || isLocalWorkspace { reload() } else { requestSync() }
        }
    }
    func openDocument(_ document: LibraryDocument) {
        selectedPage = nil;pdfNavigationRequest=nil
        if libraryInventory?.rootID(for:document.parentId) != nil { currentFolder=document.parentId }
        folderName=documents.first(where:{$0.id == currentFolder})?.name ?? rootTitle(currentFolder)
        selectedId = document.id
    }
    /// Library selection and explicit result activation carry search intent.
    /// Related/source navigation preserves the list query without inheriting
    /// its text selection or PDF page.
    func selectLibraryRow(_ id:String?) {
        selectedId=id
        guard let id,!query.isEmpty,let hit=searchResults.first(where:{$0.objectId == id}),
              let document=documents.first(where:{$0.id == id && $0.state == "active"}) else { return }
        navigationSearch=query
        if let page=hit.pageIndex { requestPDFPage(page,document:document) }
    }
    func isSelectedPDFSearchResult(_ id:String)->Bool {
        selectedId == id && !query.isEmpty
            && documents.contains(where:{$0.id == id && $0.kind == .pdf && $0.state == "active"})
            && searchResults.contains(where:{$0.objectId == id && $0.pageIndex != nil})
    }
    /// A selected List row need not write its selection binding a second time.
    /// Repeated activation therefore sends a fresh, consumable page request.
    @discardableResult
    func activateSelectedPDFSearchResult(_ id:String)->Bool {
        guard isSelectedPDFSearchResult(id),
              let hit=searchResults.first(where:{$0.objectId == id}),let page=hit.pageIndex,
              let current=try? store.loadDocument(id:id),current.kind == .pdf,current.state == "active" else { return false }
        navigationSearch=query
        let previous=pdfNavigationRequest?.id
        requestPDFPage(page,document:current)
        return pdfNavigationRequest?.id != nil && pdfNavigationRequest?.id != previous
    }
    /// Selecting a folder is a navigation action, so the search context must
    /// end along with its query. Ordinary document selection keeps search hits
    /// for Markdown highlighting and PDF page navigation.
    @discardableResult
    func openFolder(_ document: LibraryDocument) -> Bool {
        do {
            guard let current = try store.loadDocument(id: document.id), current.kind == .folder,
                  current.state == "active", !current.isCatalogTopic, !current.isNoteDirectory,
                  try (store.libraryRevisionStamp() == libraryStamp ? libraryInventory : store.legacyLibraryInventory())?.rootID(for: current.id) != nil else {
                throw StructureEditError.invalidFolder
            }
            query = "" // Cancels debounce/in-flight results before replacing the list.
            searchPresented = false
            selectedId = nil
            currentFolder = current.id
            folderName = current.name
            reload()
            return true
        } catch {
            reportLocal("打开文件夹", error: error)
            return false
        }
    }
    var sourceReturnNote:LibraryDocument? {
        guard let context=sourceReturnContext,context.sourceID == selectedId else { return nil }
        return documents.first { $0.id == context.noteID && $0.kind == .md && $0.state == "active" }
    }
    func returnToReadingNote() {
        guard let note=sourceReturnNote else { sourceReturnContext=nil;return }
        openDocument(note);sourceReturnContext=nil
    }
    func openEPUBSource(_ source: LibraryDocument, excerpt: CatalogExcerpt) {
        guard source.kind == .epub, excerpt.sourceID == source.id, excerpt.epub != nil else { return }
        openSource(source, page: nil, hash: nil)
        epubRequest = EPUBSourceRequest(sourceID: source.id, target: .excerpt(excerpt))
    }
    func openSource(_ document:LibraryDocument,page:Int?,hash:String?) {
        let origin=selected?.kind == .md && selectedId != document.id ? selectedId : nil
        openDocument(document)
        selectedPage=nil;pdfNavigationRequest=nil
        if let origin { sourceReturnContext=SourceReturnContext(noteID:origin,sourceID:document.id) }
        if document.kind == .pdf,page != nil {
            guard let hash,let path=document.pdfPath,let actual=try? DocumentStore.catalogFileHash(URL(fileURLWithPath:path)) else {
                banner="来源文件版本暂时无法核对，已打开资料，请核对原文后定位。";return
            }
            guard actual == hash else { banner="原文件已经变化，请核对原文；未跳转旧页码。";return }
        }
        if let page { requestPDFPage(page,document:document,verifiedHash:hash) }
    }
    func requestPDFPage(_ page:Int,document:LibraryDocument,verifiedHash:String?=nil) {
        guard document.kind == .pdf,
              let hash = verifiedHash ?? document.pdfPath.flatMap({ try? DocumentStore.catalogFileHash(URL(fileURLWithPath: $0)) }) else { return }
        selectedPage=page
        pdfNavigationRequest=PDFReadingNavigation(sourceIdentity:PDFReadingSource.identity(for:document),fileHash:hash,pageIndex:page)
    }
    func consumePDFNavigation(_ request:PDFReadingNavigation) {
        guard pdfNavigationRequest?.id == request.id else { return }
        selectedPage=nil;pdfNavigationRequest=nil
    }
    @discardableResult
    func savePDFReadingPosition(_ event:PDFReadingEvent,documentID:String,store:DocumentStore)->Bool {
        if sourceReturnContext?.sourceID == documentID { return true }
        guard store === self.store,selectedId == documentID,let hash=event.source.fileHash,
              event.pageIndex >= 0,event.pageIndex < event.source.pageCount else { return false }
        do {
            guard let current=try store.loadDocument(id:documentID),current.state == "active",current.kind == .pdf,
                  PDFReadingSource.identity(for:current) == event.source.identity else { return false }
            if let previous=current.catalog.readingPositions.first(where:{$0.deviceID == deviceId}),
               previous.pageIndex == event.pageIndex,previous.fileHash == hash,previous.totalPages == event.source.pageCount { return true }
            let updated = try store.recordCatalogReadingPosition(id:documentID,deviceID:deviceId,pageIndex:event.pageIndex,
                                                       totalPages:event.source.pageCount,fileHash:hash)
            if let index = documents.firstIndex(where: { $0.id == documentID }) {
                documents[index] = updated
            }
            if client != nil && !isLocalWorkspace { requestSync() }
            return true
        } catch { reportLocal("保存阅读位置",error:error);return false }
    }
    func openDocumentLink(_ url: URL) { openDocumentLink(url, from: selected) }

    func openDocumentLink(_ url: URL, from note: LibraryDocument?) {
        if url.scheme == "tokenlibrary", url.host == "document" {
            let id = url.pathComponents.last ?? ""
            guard let document = documents.first(where: { $0.id == id && $0.state == "active" }) else {
                reportLocal("打开来源",message:"来源资料已删除或尚未同步。笔记中的摘录仍保留。"); return
            }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if document.kind == .epub {
                let target: EPUBSourceRequest.Target?
                if let item = items.first(where: { $0.name == "passage" }) {
                    guard let passage = item.value.flatMap(EPUBPassage.init) else {
                        reportLocal("打开来源", message: "原文链接不完整，未跳转。")
                        return
                    }
                    target = .passage(passage)
                } else if let ref = items.first(where: { $0.name == "excerpt" })?.value {
                    guard let excerpt = note?.catalog.excerpts.first(where: { $0.id == ref && $0.sourceID == id && $0.epub != nil }) else {
                        reportLocal("打开来源", message: "笔记中找不到这条摘录的位置。")
                        return
                    }
                    target = .excerpt(excerpt)
                } else { target = nil }
                if let target {
                    if selectedId != id { openSource(document, page: nil, hash: nil) }
                    epubRequest = EPUBSourceRequest(sourceID: id, target: target)
                    return
                }
            }
            let page = items.first(where: { $0.name == "page" })?.value.flatMap(Int.init).map { max(1, $0) - 1 }
            var hash=items.first(where: { $0.name == "hash" })?.value
            if hash == nil,let note {
                let hashes=Set(note.catalog.excerpts.filter { $0.sourceID == id && $0.pageIndex == page }.compactMap(\.fileHash))
                if hashes.count == 1 { hash=hashes.first }
                else if hashes.count > 1 {
                    openDocument(document);banner="这条来源链接对应多个原文件版本，请在资料详情中选择具体摘录后定位。";return
                }
            }
            if selectedId == id, document.kind == .pdf, let page, let hash {
                guard document.catalog.originalFileHash.map({ $0 == hash }) ?? true else {
                    reportLocal("打开来源", message: "原文件已经变化，未跳转旧页码。")
                    return
                }
                requestPDFPage(page, document: document, verifiedHash: hash)
            } else { openSource(document,page:page,hash:hash) }
        } else if ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            #if canImport(UIKit)
            UIApplication.shared.open(url)
            #else
            NSWorkspace.shared.open(url)
            #endif
        }
    }
    func showLocalLibrary() {
        cancelConnection(publishNotice:false)
        stopSync()
        clearConnectionFeedback()
        store = localStore;isLocalWorkspace=true;currentFolder=DemoLibrary.rootId
        selectedId=nil;folderName="这台设备";reload()
    }
    func copyLocalDocumentsToConnectedLibrary() {
        guard !isLocalWorkspace,let session else { return }
        do {
            let inventory=try localStore.legacyLibraryInventory()
            let roots=inventory.rootIDs
            var count=0
            for root in roots { count += try store.importLocalLibrary(from:localStore,sourceRootID:root,targetRootID:session.rootId).importedDocuments }
            banner="已复制 \(count) 项本机资料，原本机副本保留。"+(inventory.unresolvedDocumentIDs.isEmpty ? "" : "另有 \(inventory.unresolvedDocumentIDs.count) 项目录位置待恢复，请在本机库查看；这些项目尚未复制。")
            catalogChanged()
        } catch { reportLocal("迁入本机资料",error:error) }
    }
    func showConnectedLibrary() {
        guard let session, let url = client?.baseURL else { showConnection();return }
        do {
            cancelConnection(publishNotice:false)
            stopSync()
            clearConnectionFeedback()
            store = try workspaces.store(server:url,libraryId:session.libraryId)
            try store.bindWorkspace(server:url.absoluteString,libraryId:session.libraryId,rootId:session.rootId)
            isLocalWorkspace=false;currentFolder=session.rootId;selectedId=nil;folderName="资料库"
            reload();requestSync()
        } catch { reportLocal("打开资料库",error:error) }
    }

    func setAppearance(_ style: AppearanceStyle) {
        appearance = style
        appearanceStore.style = style
    }

    var token: String? { session?.sessionToken }

    var colorScheme: ColorScheme? {
        switch appearance.mappedScheme {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    var selected: LibraryDocument? {
        guard let id = selectedId, let listed = documents.first(where: { $0.id == id && $0.state == "active" }) else { return nil }
        guard listed.kind == .md else { return listed }
        return (try? store.loadDocument(id: id)) ?? listed
    }

    private var libraryStamp: String?
    private var shelfReloadQueued = false

    func scheduleShelfReload() {
        guard !shelfReloadQueued else { return }
        shelfReloadQueued = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            shelfReloadQueued = false
            reload()
        }
    }

    func reload() {
        let stamp = try? store.libraryRevisionStamp()
        if let stamp, stamp == libraryStamp { return }
        do {
            documents = try store.listDocuments(includeTrashed: true, includeBodies: false)
            libraryInventory=try store.legacyLibraryInventory()
            pendingCount = try store.pending().count
            libraryStamp = stamp
        } catch { reportLocal("读取本机资料", error: error); return }
        lastSyncAt=(preferences.object(forKey:lastSyncPreferenceKey) as? TimeInterval).map(Date.init(timeIntervalSince1970:))
        if !query.isEmpty { updateSearch() }
        if let id = selectedId, documents.contains(where: { $0.id == id && $0.state == "active" }) == false {
            selectedId = nil
        }
    }

    private static func lastSyncPreferenceKey(for root:URL) -> String {
        "sync.lastSuccess."+BlobIntegrity.sha256(Data(root.standardizedFileURL.path.utf8))
    }
    private var lastSyncPreferenceKey:String { Self.lastSyncPreferenceKey(for:store.root) }
    func recordSuccessfulSync(at date:Date=Date()) {
        lastSyncAt=date
        preferences.set(date.timeIntervalSince1970,forKey:lastSyncPreferenceKey)
    }

    static func synchronizeInBackground(directory explicitDirectory:URL?=nil,
                                        preferences suppliedPreferences:UserDefaults?=nil,
                                        credentials suppliedCredentials:(any SessionCredentialStore)?=nil,
                                        credentialWait:Duration = .seconds(3), timeBudget:Duration = .seconds(25),
                                        homeServer: HomeServer? = HomeServer.bundled,
                                        makeClient:@escaping @Sendable (URL,String)->SyncClient = { libraryConnectedClient(url:$0, deviceId:$1) }) async -> BackgroundSyncOutcome {
        let preferences=suppliedPreferences ?? defaultPreferences
        guard let rawServer=preferences.string(forKey:"connection.server"),let server=try? ServerAddress.normalize(rawServer),
              let libraryID=preferences.string(forKey:"connection.libraryId"),!libraryID.isEmpty,
              let rootID=preferences.string(forKey:"connection.rootId"),!rootID.isEmpty,
              let deviceID=preferences.string(forKey:"connection.deviceId"),!deviceID.isEmpty else { return .notConfigured }
        if let homeServer, !homeServer.permits(server) { return .notConfigured }
        let directory=explicitDirectory ?? verificationDirectory ?? FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("TokenLibrary",isDirectory:true)
        let credentials=suppliedCredentials ?? AsyncSessionVault(vault:SessionVault(service:
            verificationDirectory.map { "TokenLibrary.verification.\($0.lastPathComponent)" } ?? "TokenLibrary.sessions"))
        let result=await BackgroundSyncRunner.run(server:server,libraryID:libraryID,rootID:rootID,deviceID:deviceID,
            workspaces:LibraryWorkspaceManager(baseDirectory:directory),credentials:credentials,
            credentialWait:credentialWait,timeBudget:timeBudget,makeClient:makeClient)
        guard !Task.isCancelled else { return .cancelled }
        if case let .synchronized(root,date)=result {
            preferences.set(date.timeIntervalSince1970,forKey:lastSyncPreferenceKey(for:root))
        }
        return result
    }

    func beginLogin() {
        guard !connectionBusy else { return }
        cancelSessionRestore()
        connectionTask = Task { guard !Task.isCancelled else { return };await login() }
    }

    func setConnectionBanner(_ message:String) {
        banner=message;bannerIsConnectionStatus=true
    }
    private func clearConnectionFeedback() {
        connectionError=nil
        if bannerIsConnectionStatus { banner="" }
    }

    func cancelConnection(publishNotice:Bool=true) {
        let wasWaiting = connectionBusy || restoringSession
        connectionRunID = nil; connectionTask?.cancel(); connectionTask = nil
        connectionBusy = false; cancelSessionRestore()
        // A running Security.framework call is not cancellable. Its eventual
        // result is ignored; this only stops this UI request from taking effect.
        if wasWaiting && publishNotice { setConnectionBanner("已停止本次连接等待。本机资料仍可使用；系统中的授权请求可能仍会继续。") }
    }

    func useOffline() {
        cancelConnection(publishNotice:false)
        clearConnectionFeedback()
        offlineAccess = true
    }

    func showConnection() {
        cancelConnection()
        offlineAccess = false
        connectionError = nil
        banner = ""
    }

    private func connectionURL() throws -> URL {
        let url = try ServerAddress.normalize(server)
        if let homeServer, !homeServer.permits(url) { throw SyncFailure.invalidAddress }
        return url
    }

    func testConnection() {
        guard !connectionBusy else { return }
        cancelSessionRestore()
        connectionTask = Task {
            guard !Task.isCancelled else { return }
            let runID = UUID(); connectionRunID = runID
            connectionBusy = true
            connectionError = nil
            setConnectionBanner("正在检查服务器…")
            defer { if connectionRunID == runID { connectionBusy = false; connectionRunID = nil } }
            do {
                let url = try connectionURL()
                let readiness = try await makeClient(url, deviceId).checkReadiness()
                try Task.checkCancellation()
                guard connectionRunID == runID else { return }
                server = url.absoluteString
                setConnectionBanner(readiness.maintenance
                    ? "服务器可连接，正在备份维护。可以继续本地编辑，稍后再提交。"
                    : (homeLogin == nil ? "服务器可连接。输入账号密码后登录。" : "家庭书库可以连接。"))
            } catch is CancellationError {
                if connectionRunID == runID { setConnectionBanner("已取消连接检查。") }
            } catch {
                if connectionRunID == runID { reportConnection(error,invalidatesSession:false) }
            }
        }
    }

    func reportConnection(_ error:Error,invalidatesSession:Bool=true) {
        let failure = SyncFailure.from(error)
        if failure.kind == .unauthorized && invalidatesSession {
            if let url = client?.baseURL, let token = session?.sessionToken {
                let access = credentials
                Task { try? await access.delete(server: url, matchingSessionToken: token) }
            }
            session = nil
            client = nil
            offlineAccess = true
            tryHomeLogin()
        }
        connectionError = "\(failure.title)\n\(failure.message)\n\(failure.recoverySuggestion ?? "")"
        banner = ""
    }

    func login() async {
        guard !connectionBusy else { return }
        cancelSessionRestore()
        let runID = UUID(), originalStore = store
        connectionRunID = runID
        connectionBusy = true
        connectionError = nil
        banner = ""
        defer {
            if connectionRunID == runID { connectionBusy = false; connectionRunID = nil; credentialNotice = nil }
        }
        guard !password.isEmpty || homeLogin != nil else {
            connectionError = "请输入密码后登录，也可以先只在这台设备上使用。"
            return
        }
        do {
            let url = try connectionURL()
            let enteredUsername = homeLogin?.username ?? username
            let secret: String
            if let homeLogin {
                guard homeLogin.server == url else { throw SyncFailure.invalidAddress }
                credentialNotice = "正在从这台 Mac 的钥匙串读取登录信息…"
                do { secret = try await homeLogin.readPassword() }
                catch {
                    if connectionRunID == runID { connectionError = "无法读取家庭登录信息，请解锁这台 Mac 的钥匙串后重试。" }
                    return
                }
                guard !Task.isCancelled, connectionRunID == runID, originalStore === store,
                      (try? connectionURL()) == url else { return }
                credentialNotice = nil
                setConnectionBanner("正在连接家庭书库…")
            } else { secret = password }
            let c = makeClient(url, deviceId)
            let r = try await c.login(username: enteredUsername, password: secret)
            guard !Task.isCancelled, connectionRunID == runID, store === originalStore else {
                Task { try? await c.logoutSession() }
                return
            }
            let workspace = try workspaces.store(server:url,libraryId:r.libraryId)
            try workspace.bindWorkspace(server:url.absoluteString,libraryId:r.libraryId,rootId:r.rootId)
            credentialNotice = "正在安全保存登录信息。可以停止等待；系统中的授权请求可能仍会继续。"
            do { try await credentials.save(SavedLibrarySession(username: enteredUsername, login: r), server: url) }
            catch {
                Task { try? await c.logoutSession() }
                throw error
            }
            guard !Task.isCancelled, connectionRunID == runID, store === originalStore,
                  (try? ServerAddress.normalize(server)) == url else {
                // An in-flight system save can finish after UI cancellation.
                // Remove only that cancelled token, never a newer login's token.
                let access = credentials
                Task {
                    try? await access.delete(server: url, matchingSessionToken: r.sessionToken)
                    try? await c.logoutSession()
                }
                return
            }
            stopSync()
            selectedId = nil
            session = r
            client = c
            username = enteredUsername
            store = workspace
            isLocalWorkspace = false
            server = url.absoluteString
            preferences.set(server, forKey: "connection.server")
            preferences.set(username, forKey: "connection.username")
            preferences.set(r.libraryId, forKey: "connection.libraryId")
            preferences.set(r.rootId, forKey: "connection.rootId")
            if homeLogin != nil { preferences.removeObject(forKey: HomeLogin.signedOutKey) }
            password = ""
            offlineAccess = true
            currentFolder = r.rootId
            folderName = "资料库"
            setConnectionBanner(connectedSyncBanner)
            reload()
            requestSync()
        } catch is CancellationError {
            if connectionRunID == runID { setConnectionBanner("已停止本次登录等待。") }
        } catch {
            if connectionRunID == runID { reportConnection(error,invalidatesSession:false) }
        }
    }

    func logout() {
        people.lock()
        if homeLogin != nil { preferences.set(true, forKey: HomeLogin.signedOutKey) }
        cancelConnection()
        stopSync()
        let previousClient = client, previousToken = session?.sessionToken
        let url = client?.baseURL ?? (try? ServerAddress.normalize(preferences.string(forKey:"connection.server") ?? ""))
        session = nil
        client = nil
        let serverLogout: Task<Bool, Never>? = previousClient.map { previousClient in
            Task { do { try await previousClient.logoutSession(); return true } catch { return false } }
        }
        password = ""
        offlineAccess = true
        connectionError = nil
        guard let url, homeServer?.permits(url) != false else { setConnectionBanner("已退出。这台设备上的资料仍可继续编辑。"); return }
        let runID = UUID(), access = credentials
        connectionRunID = runID; connectionBusy = true
        credentialNotice = "已停止同步，正在移除安全登录信息；本机资料可继续编辑。"
        connectionTask = Task {
            defer {
                if connectionRunID == runID { connectionRunID = nil; connectionBusy = false; credentialNotice = nil }
            }
            do {
                let token: String?
                if let previousToken { token = previousToken }
                else { token = try await access.load(server: url)?.login.sessionToken }
                guard !Task.isCancelled, connectionRunID == runID else { return }
                if let token { try await access.delete(server: url, matchingSessionToken: token) }
                let revoked = await serverLogout?.value ?? true
                guard !Task.isCancelled, connectionRunID == runID else { return }
                setConnectionBanner(revoked ? "已退出。这台设备上的资料仍可继续编辑。" : "安全登录信息已移除，这台设备上的资料仍可编辑。服务器会话撤销暂未确认。")
            } catch {
                guard !Task.isCancelled, connectionRunID == runID else { return }
                reportLocal("移除安全登录信息", error: error)
                setConnectionBanner("本次同步已停止，安全登录信息尚未移除。可以重试退出；本机资料仍保留。")
            }
        }
    }

    private func stopSync() {
        syncTask?.cancel();syncTask=nil;syncRunID=nil;syncRequested=false;syncing=false
        importedID=nil;renameTarget=nil;moveTarget=nil;sourceReturnContext=nil;shelfDownloads.removeAll()
    }

    func documentNeedsLocalFile(_ document: LibraryDocument) -> Bool {
        if document.kind.isBookFile {
            guard document.originalBlobID != nil else { return false }
            return !(document.pdfPath.map { FileManager.default.fileExists(atPath: $0) } ?? false)
        }
        guard document.kind == .md, let assets = try? JSONValue.parse(document.assetsJSON).array else { return false }
        for value in assets {
            guard let asset = value.object, asset["blobId"]?.string ?? asset["id"]?.string != nil,
                  let path = asset["path"]?.string else { continue }
            guard let file = try? store.resolveAttachment(path: path), FileManager.default.fileExists(atPath: file.path) else { return true }
        }
        return false
    }

    func materializeOpenedDocument(_ id: String) async {
        let activeStore = store
        let run = UUID()
        openRun = run
        openDownloadError = nil
        openProgress = nil
        guard let doc = try? activeStore.loadDocument(id: id) else { return }
        do {
            if documentNeedsLocalFile(doc) {
                guard let client, !isLocalWorkspace else {
                    openDownloadError = "登录后才能从服务器下载这一本。"
                    return
                }
                _ = try await client.downloadOpenedDocument(doc, store: activeStore) { [weak self] bytes, total in
                    Task { @MainActor in
                        guard let self, self.openRun == run, self.store === activeStore, total > 0 else { return }
                        self.openProgress = Double(bytes) / Double(total)
                    }
                }
            }
            guard !Task.isCancelled, run == openRun, activeStore === store, selectedId == id,
                  let current = try activeStore.loadDocument(id: id) else { return }
            if documentNeedsLocalFile(current) { openDownloadError = "文件暂时不可用，请重试。" }
            if current.kind.isBookFile, let index = documents.firstIndex(where: { $0.id == id }),
               documents[index] != current {
                if current.kind == .pdf, let navigation = pdfNavigationRequest,
                   navigation.sourceIdentity == PDFReadingSource.identity(for: doc), doc.pdfBlobId == current.pdfBlobId {
                    requestPDFPage(navigation.pageIndex, document: current, verifiedHash: navigation.fileHash)
                }
                documents[index] = current
            }
            openRun = UUID()
            openProgress = nil
        } catch {
            guard !Task.isCancelled, run == openRun, activeStore === store, selectedId == id else { return }
            openDownloadError = error.localizedDescription
        }
    }

    func requestSync() {
        guard let activeClient=client, !isLocalWorkspace else { reload();return }
        syncRequested = true
        guard syncTask == nil else { return }
        let activeStore=store,rootID=session?.rootId,runID=UUID()
        syncRunID=runID
        syncTask = Task { [self] in
            guard !Task.isCancelled,syncRunID == runID,activeStore === store,activeClient === client else { return }
            syncing = true
            defer {
                if syncRunID == runID { syncing=false;syncTask=nil;syncRunID=nil;reload() }
            }
            while syncRequested && !Task.isCancelled {
                syncRequested = false
                do {
                    try await Task.sleep(for: .milliseconds(500))
                    guard activeClient === client,activeStore === store,!isLocalWorkspace else { return }
                    activeClient.onLibraryPage = { [weak self] in
                        Task { @MainActor in self?.scheduleShelfReload() }
                    }
                    let result = try await activeClient.synchronize(store:activeStore,rootId:rootID)
                    try Task.checkCancellation()
                    guard activeStore === store,activeClient === client,syncRunID == runID else { return }
                    attemptedHomeLogin = false
                    connectionError=nil;recordSuccessfulSync()
                    let remaining=try activeStore.pending().count
                    let finished = remaining == 0 ? syncFinishedBanner : "已同步本轮更改，其余内容等待下一轮。"
                    setConnectionBanner(result.conflicts>0 ? "同步完成，存在需要处理的冲突。" : finished)
                    reload()
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled,activeStore === store,activeClient === client,syncRunID == runID else { return }
                    reportConnection(error);return
                }
            }
        }
    }

    func reportLocal(_ action: String, error: Error) {
        reportLocal(action,message:error.localizedDescription)
    }

    func reportLocal(_ action: String, message: String) {
        localOperationAction = action
        localOperationError = "\(action)失败：\(message)"
    }

    func dismissLocalOperationError(for action:String?=nil) {
        guard action == nil || localOperationAction == action else { return }
        localOperationError = nil
        localOperationAction = nil
    }

    var workspaceStatusTitle:String {
        if isLocalWorkspace { return "这台设备" }
        return session == nil ? "资料库（离线）" : "资料库"
    }

    var syncStatusLine: String {
        if session == nil || isLocalWorkspace { return "未登录，这台设备不会和服务器同步" }
        if syncing {
            return usesOnDemandMedia ? "正在同步目录。文件在打开时下载。" : "正在和服务器同步…"
        }
        if connectionError != nil { return "同步没有完成，可在设置里再试一次" }
        if let at = lastSyncAt { return syncIdleLine(at) }
        return "已登录，等待和服务器同步"
    }

    private func validName(_ name:String)->Bool { FileNames.isValidStoredName(name) }
    private func uniqueName(_ name:String,parent:String,kind:DocKind = .md)->String {
        let names=Set(documents.filter { $0.parentId == parent && $0.state == "active" }.map { FileNames.comparisonKey($0.name) })
        return FileNames.availableName(name,kind:kind,takenKeys:names)
    }

    private func canCreate(in parent: String)->Bool {
        if isLocalWorkspace,libraryInventory?.rootIDs.contains(parent) == true { return true }
        let expectedRoot=isLocalWorkspace ? DemoLibrary.rootId : (session?.rootId ?? preferences.string(forKey:"connection.rootId"))
        if parent == expectedRoot { return true }
        if let folder=documents.first(where:{$0.id == parent}),folder.kind == .folder,folder.state == "active",!folder.isNoteDirectory,folder.catalog.category != .topic,
           (isLocalWorkspace ? libraryInventory?.rootID(for:parent) : LibraryHierarchy.rootID(for:parent,documents:documents,localRootID:expectedRoot ?? DemoLibrary.rootId)) != nil { return true }
        reportLocal("新建资料",message:"当前位置不可用于新建资料，请返回资料库根目录或选择一个普通文件夹。")
        return false
    }

    func newNote(in destination: String? = nil) {
        let parent = destination ?? currentFolder
        guard canCreate(in: parent) else { return }
        let doc = LibraryDocument(
            id: UUID().uuidString.lowercased(), kind: .md, parentId: parent, name: uniqueName("未命名.md", parent: parent),
            markdown: "# 新笔记\n\n", pdfPath: nil, revision: 0, localGeneration: 0,
            state: "active", purgeAt: nil, status: .pending, annotationsJSON: "[]"
        )
        do {
            var value = doc
            value.metadataJSON = try CatalogMetadata(category: .note).json()
            _ = try store.createDocument(value)
        }
        catch { reportLocal("新建笔记", error: error); return }
        reload()
        selectedId = doc.id
        requestSync()
    }

    @discardableResult
    func newFolder(named proposed: String? = nil, in destination: String? = nil) -> String? {
        let parent = destination ?? currentFolder
        guard canCreate(in: parent) else { return nil }
        let name = proposed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? uniqueName("新文件夹", parent: parent, kind: .folder)
        guard FileNames.isValidStoredName(name) else {
            reportLocal("新建文件夹", error: StructureEditError.invalidName)
            return nil
        }
        let doc = LibraryDocument(
            id: UUID().uuidString.lowercased(), kind: .folder, parentId: parent, name: name,
            markdown: "", pdfPath: nil, revision: 0, localGeneration: 0,
            state: "active", purgeAt: nil, status: .pending, annotationsJSON: "[]"
        )
        do { _ = try store.createDocument(doc, deduplicateName: proposed == nil) }
        catch { reportLocal("新建文件夹", error: error); return nil }
        reload()
        requestSync()
        return doc.id
    }

    func importFile(url: URL, into destination: String? = nil, openAfterImport: Bool = true) {
        if url.pathExtension.lowercased() == "epub" {
            let parent = destination ?? currentFolder
            let scoped = url.startAccessingSecurityScopedResource()
            Task {
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                await importEPUB(url: url, into: parent, openAfterImport: openAfterImport)
            }
            return
        }
        importedID = nil
        dismissLocalOperationError(for:"导入")
        do {
            let id = try importCheckedFile(url: url, into: destination ?? currentFolder)
            if let id {
                if openAfterImport { selectedId = id } else { importedID = id }
            }
        }
        catch { reportLocal("导入", error: error) }
    }

    func importEPUB(url: URL, into parent: String, openAfterImport: Bool) async {
        guard canCreate(in: parent) else { return }
        let target = store
        let unfiled = savedRoots.contains(parent)
        let name = uniqueName(url.lastPathComponent, parent: parent, kind: .epub)
        importedID = nil
        dismissLocalOperationError(for: "导入")
        do {
            guard validName(name) else { throw CocoaError(.fileReadInvalidFileName) }
            let id = try await Task.detached(priority: .userInitiated) {
                let data = try EPUBBook.read(url)
                let book = try EPUBBook(data: data)
                _ = try await book.chapter(0)
                var catalog = CatalogMetadata(category: .book)
                catalog.title = book.title
                catalog.authors = book.authors
                catalog.inbox = unfiled
                catalog.originalFilename = url.lastPathComponent
                catalog.importedAt = Date()
                let asset = try target.importAttachment(data: data, fileName: name, mime: EPUBBook.mime)
                catalog.originalFileHash = asset.sha256
                let doc = LibraryDocument(id: UUID().uuidString.lowercased(), kind: .epub, parentId: parent,
                    name: name, markdown: "", pdfPath: try target.resolveAttachment(path: asset.path).path,
                    revision: 0, localGeneration: 0, state: "active", purgeAt: nil, status: .pending,
                    annotationsJSON: "[]", metadataJSON: try catalog.json(), pdfBlobId: asset.blobId)
                return try target.createDocument(doc, deduplicateName: true).id
            }.value
            guard target === store else { return }
            reload()
            requestSync()
            if openAfterImport { selectedId = id } else { importedID = id }
        } catch { if target === store { reportLocal("导入", error: error) } }
    }

    private func importCheckedFile(url: URL, into parent: String) throws -> String? {
        guard canCreate(in: parent) else { return nil }
        let ext = url.pathExtension.lowercased()
        guard ["md", "markdown", "pdf"].contains(ext) else {
            reportLocal("导入",message:"支持导入 EPUB、PDF、.md 和 .markdown 文件。")
            return nil
        }
        let unfiled = savedRoots.contains(parent)
        if ext != "pdf" {
            let result=try store.importMarkdownFile(url:url,parentID:parent, inbox:unfiled)
            importNotice=result.warnings.isEmpty ? nil : result.warnings.joined(separator:"\n\n")
            reload()
            // The shelf omits note bodies. Keep the one we just imported available
            // immediately, without loading every other note in the library.
            if let index = documents.firstIndex(where: { $0.id == result.document.id }) {
                documents[index].markdown = result.document.markdown
            }
            requestSync()
            return result.document.id
        }
        let name = uniqueName(url.lastPathComponent, parent: parent,kind:.pdf)
        guard validName(name) else { throw CocoaError(.fileReadInvalidFileName) }
        let data = try PDFImportValidation.read(url: url)
        var metadata=CatalogMetadata(category: .unclassified)
        metadata.inbox=unfiled;metadata.originalFilename=url.lastPathComponent
        metadata.importedAt=Date()
        do {
            let asset=try store.importAttachment(data:data,fileName:name,mime:"application/pdf")
            metadata.originalFileHash = asset.sha256
            let dest=try store.resolveAttachment(path:asset.path)
            let doc = LibraryDocument(
                id: UUID().uuidString.lowercased(), kind: .pdf, parentId: parent, name: name,
                markdown: "", pdfPath: dest.path, revision: 0, localGeneration: 0,
                state: "active", purgeAt: nil, status: .pending, annotationsJSON: "[]",metadataJSON:try metadata.json(),pdfBlobId:asset.blobId
            )
            _ = try store.createDocument(doc, deferPDFText: true)
            reload()
            requestSync()
            return doc.id
        }
    }

    func beginRename(_ doc: LibraryDocument) {
        renameDraft = FileNames.editingBase(doc.name, kind: doc.kind)
        renameTarget = doc
    }

    func commitRename() {
        if let doc = renameTarget {
            rename(doc, to: renameDraft)
        }
        renameTarget = nil
    }

    func rename(_ doc: LibraryDocument, to name: String) {
        let fresh: LibraryDocument
        do {
            guard let renamed = try store.renameDocument(id: doc.id, to: name) else { throw StoreError.notFound }
            fresh = renamed
        } catch { reportLocal("重命名", error: error); return }
        if currentFolder == doc.id { folderName = fresh.name }
        reload()
        requestSync()
    }

    @discardableResult
    func move(_ doc:LibraryDocument,to parent:String)->Bool {
        do { _ = try store.moveDocument(id:doc.id,to:parent) }
        catch { reportLocal("移动",error:error);return false }
        reload();requestSync();return true
    }

    func delete(_ doc: LibraryDocument) {
        do { try store.trash(id: doc.id) }
        catch { reportLocal("移入回收站", error: error); return }
        if selectedId == doc.id { selectedId = nil }
        reload()
        requestSync()
    }

    func prepareExport(_ doc: LibraryDocument) {
        do {
            guard let current = try store.loadDocument(id: doc.id) else { throw StoreError.notFound }
            let data: Data
            if current.kind == .md {
                let output = try store.exportPortableMarkdown(id: current.id)
                data = output.data
                exportType = output.isArchive ? .zip : (UTType(filenameExtension: "md") ?? .plainText)
                exportName = output.filename
            } else if current.kind == .epub {
                guard let path = current.originalPath else { throw TransferError.missingFile }
                data = try EPUBBook.read(store.resolveAttachment(path: path))
                exportType = .epub
            } else if current.kind == .pdf {
                guard let path = current.pdfPath else { throw StoreError.notFound }
                let source = try Data(contentsOf: URL(fileURLWithPath: path))
                let annotations = try JSONDecoder().decode([PDFTextAnnotation].self, from: Data(current.annotationsJSON.utf8))
                data = try PDFExport.exportAnnotated(pdfData: source, annotations: annotations,currentPDFBlobId:current.pdfBlobId)
                exportType = .pdf
            } else { return }
            exportFile = LibraryExportFile(data: data)
            if current.kind != .md { exportName = current.name }
            exportPresented = true
        } catch { reportLocal("导出", error: error) }
    }

    func restore(_ doc: LibraryDocument) {
        trashError = nil
        do { try store.restore(id: doc.id) }
        catch { reportLocal("还原", error: error); return }
        reload()
        requestSync()
    }

    func trashBatchDescendantCounts() -> [String: Int] {
        (try? store.trashBatchDescendantCounts()) ?? [:]
    }

    @discardableResult
    func permanentlyDeleteTrash(ids: [String]) async -> Bool {
        guard !purgingTrash, !ids.isEmpty else { return false }
        let activeStore = store
        let activeClient = client
        let localWorkspace = isLocalWorkspace
        let rootID = session?.rootId
        purgingTrash = true
        trashError = nil
        defer {
            if activeStore === store { purgingTrash = false }
        }
        do {
            if localWorkspace {
                _ = try activeStore.permanentlyDeleteLocalTrash(ids: ids)
                reload()
                return true
            }
            let plan = try activeStore.trashPurgePlan(for: ids)
            if plan.allIDs.isEmpty {
                reload()
                return true
            }
            if plan.cloudIDs.isEmpty {
                _ = try activeStore.permanentlyDeleteLocalTrash(ids: plan.localOnlyIDs)
                reload()
                return true
            }
            guard let activeClient, session != nil else {
                trashError = "永久删除已同步资料需要连接服务器；未连接时资料会在 \(DocumentStore.defaultTrashRetentionDays) 天到期后自动清理。"
                return false
            }
            _ = try await activeClient.purgeTrash(ids: ids, store: activeStore, rootId: rootID)
            guard activeStore === store else { return true }
            reload()
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard activeStore === store else { return false }
            let failure = SyncFailure.from(error)
            if failure.statusCode == 409 && failure.serverCode == "NOT_TRASHED" {
                trashError = "\(failure.title)：\(failure.message)"
                requestSync()
                return false
            }
            if failure.kind == .unauthorized {
                reportConnection(error)
            }
            let suggestion = failure.recoverySuggestion.map { " \($0)" } ?? ""
            trashError = "\(failure.title)：\(failure.message)\(suggestion)"
            return false
        }
    }

    @discardableResult
    func savePDFAnnotations(document:LibraryDocument, store targetStore:DocumentStore, base:[PDFTextAnnotation], proposed:[PDFTextAnnotation]) -> Bool {
        do {
            _ = try targetStore.savePDFAnnotationEdit(id:document.id,expectedPDFBlobId:document.pdfBlobId,expectedPDFPath:document.pdfPath,base:base,proposed:proposed)
            if targetStore === store { reload();requestSync() }
            return true
        } catch { reportLocal("保存批注",error:error);return false }
    }

    func updateSearch() {
        searchTask?.cancel()
        let text=query.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty else { searchResults=[];searchCoverage=nil;searching=false;return }
        searching=true
        let currentStore=store
        searchTask=Task {
            do {
                try await Task.sleep(for:.milliseconds(150))
                let currentRevision = shelfRevision
                let cachedCoverage = coverageRevision == currentRevision ? searchCoverage : nil
                let work = Task.detached(priority: .userInitiated) {
                    let hits = try currentStore.searchDetails(query: text, limit: .max, excerptLimit: 120)
                    try Task.checkCancellation()
                    return (hits, try cachedCoverage ?? currentStore.searchCoverage())
                }
                let (hits, coverage) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                guard currentStore === store,query.trimmingCharacters(in:.whitespacesAndNewlines) == text else { return }
                searchResults = hits
                searchRevision &+= 1
                searchCoverage=coverage
                coverageRevision = currentRevision
                searching=false
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled,currentStore === store,query.trimmingCharacters(in:.whitespacesAndNewlines) == text else { return }
                searchResults = []
                searchCoverage = nil
                searchRevision &+= 1
                searching=false;reportLocal("搜索",error:error)
            }
        }
    }
    func visibleDocs() -> [LibraryDocument] {
        if query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            return documents.filter { $0.state == "active" && $0.parentId == currentFolder && !$0.isNotebookItem && $0.catalog.category != .topic }.sorted(by:LibraryDocument.folderFirst)
        }
        let byID=Dictionary(uniqueKeysWithValues:documents.map { ($0.id,$0) })
        let notebook = NotebookIndex(documents)
        return searchResults.compactMap { byID[$0.objectId] }.filter {
            $0.state == "active" && !$0.parentId.isEmpty && !$0.isNoteDirectory &&
                notebook.homes[$0.id]?.kind != .book && $0.catalog.category != .topic
        }
    }
    func drop(_ ids: [String], onto folder: LibraryDocument) -> Bool {
        guard folder.kind == .folder, !folder.isNoteDirectory else { return false }
        var moved = false
        for id in ids {
            guard let item = documents.first(where: { $0.id == id }) else { continue }
            if item.id == folder.id { continue }
            if item.kind == .folder && item.isAncestor(of: folder, in: documents) { continue }
            moved = move(item,to:folder.id) || moved
        }
        return moved
    }

    var isAtRoot: Bool {
        documents.first(where: { $0.id == currentFolder })?.parentId.isEmpty ?? true
    }

    func rootFor(_ folder:String)->String {
        libraryInventory?.rootID(for:folder) ?? LibraryHierarchy.rootID(for:folder,documents:documents) ?? (isLocalWorkspace ? DemoLibrary.rootId : (session?.rootId ?? currentFolder))
    }

    var savedRoots: [String] {
        if isLocalWorkspace { return libraryInventory?.rootIDs ?? [DemoLibrary.rootId] }
        return [session?.rootId ?? preferences.string(forKey:"connection.rootId") ?? currentFolder].filter { !$0.isEmpty }
    }
    var unresolvedDocuments:[LibraryDocument] {
        guard isLocalWorkspace,let inventory=libraryInventory else { return [] }
        let ids=Set(inventory.unresolvedDocumentIDs)
        return documents.filter { ids.contains($0.id) && $0.state == "active" }
    }

    func rootTitle(_ root: String) -> String {
        if root == DemoLibrary.rootId { return "这台设备" }
        if root == session?.rootId { return "已同步" }
        return "已保存 · \(root.prefix(6))"
    }

    func goUp() {
        guard !isAtRoot else { return }
        if let cur = documents.first(where: { $0.id == currentFolder }) {
            currentFolder = cur.parentId
            folderName = documents.first(where: { $0.id == cur.parentId })?.name ?? "资料库"
            reload()
        }
    }
}

#if os(iOS)
@MainActor private final class BackgroundSyncLease {
    static let shared = BackgroundSyncLease()
    private var id: UIBackgroundTaskIdentifier = .invalid
    var active: Bool { id != .invalid }
    func begin() {
        guard id == .invalid else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: "TokenLibrary.sync") {
            BackgroundSyncLease.shared.end()
            TokenLibraryApp.scheduleBackgroundSync()
        }
    }
    func end() {
        guard id != .invalid else { return }
        let current = id
        id = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }
}
#endif

public struct TokenLibraryRoot: View {
    @State private var model: AppModel?
    @State private var startupError: String?
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @State private var backgroundLoop: Task<Void, Never>?
    #endif
    private let syncTimer = Timer.publish(every: 20, on: .main, in: .common).autoconnect()
    public init() {}
    public var body: some View {
        Group {
            if let model {
                LibrarySessionView(model:model)
            } else if let startupError {
                InkUnavailable(title: "无法打开本机资料库", symbol: "externaldrive.badge.exclamationmark", message: startupError) {
                    Button("重试") { initialize() }
                }
            } else { ProgressView("正在打开资料库…") }
        }
        .task { if model == nil { initialize() }; model?.requestSync() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                stopBackgroundSync()
                model?.reload(); model?.requestSync(); model?.people.synchronize()
            } else {
                if phase == .background { model?.people.lock() }
                startBackgroundSync()
            }
        }
        .onReceive(syncTimer) { _ in if scenePhase == .active { model?.requestSync(); model?.people.synchronize() } }
    }
    #if os(iOS)
    private func startBackgroundSync() {
        BackgroundSyncLease.shared.begin()
        guard BackgroundSyncLease.shared.active, backgroundLoop == nil else { return }
        backgroundLoop = Task { @MainActor in
            while !Task.isCancelled && BackgroundSyncLease.shared.active {
                model?.requestSync()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }
    private func stopBackgroundSync() {
        backgroundLoop?.cancel()
        backgroundLoop = nil
        BackgroundSyncLease.shared.end()
    }
    #else
    private func startBackgroundSync() {}
    private func stopBackgroundSync() {}
    #endif
    private func initialize() {
        do { model = try AppModel();startupError=nil }
        catch { startupError="\(error.localizedDescription)\n原文件仍保留。请检查磁盘空间和目录权限后重试。" }
    }
}

#if os(macOS)
/// The Mac navigation bar drags the window, and a double-click there zooms it.
/// Traffic lights, menus, and the search field still receive their own clicks.
private struct MacTitlebarGestures: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { HookView() }
    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? HookView)?.install()
    }
    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? HookView)?.removeMonitor()
    }

    final class HookView: NSView {
        private var monitor: Any?
        private var armed: NSEvent?
        private var dragging = false
        private weak var tracked: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            install()
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil { removeMonitor() }
        }
        func install() {
            guard let window else { return }
            if tracked === window, monitor != nil { return }
            removeMonitor()
            tracked = window
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                self?.handle(event) ?? event
            }
        }
        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            armed = nil
            dragging = false
            tracked = nil
        }
        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window = tracked, event.window === window else { return event }
            switch event.type {
            case .leftMouseDown:
                let point = event.locationInWindow
                guard point.x.isFinite, point.y.isFinite else { return event }
                guard Self.inBar(point, window: window), !Self.passes(Self.hit(point, window: window), window: window, point: point) else {
                    armed = nil
                    dragging = false
                    return event
                }
                if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
                if event.clickCount >= 2 {
                    armed = nil
                    window.zoom(nil)
                    return nil
                }
                armed = event
                return nil
            case .leftMouseDragged:
                if dragging { return nil }
                guard let start = armed else { return event }
                let moved = hypot(event.locationInWindow.x - start.locationInWindow.x, event.locationInWindow.y - start.locationInWindow.y)
                guard moved > 3 else { return nil }
                armed = nil
                dragging = true
                window.performDrag(with: start)
                return nil
            case .leftMouseUp:
                if dragging || armed != nil {
                    dragging = false
                    armed = nil
                    return event.window === window ? nil : event
                }
                return event
            default:
                return event
            }
        }
        private static func inBar(_ point: NSPoint, window: NSWindow) -> Bool {
            guard let theme = window.contentView?.superview else { return false }
            let split = window.contentLayoutRect.maxY
            let top = theme.bounds.height
            let band = top - split
            if band > 12, band < 240, point.y >= split - 1, point.y <= top + 2,
               point.x >= -1, point.x <= theme.bounds.width + 1 {
                return true
            }
            guard let container = window.standardWindowButton(.closeButton)?.superview else { return false }
            let frame = container.convert(container.bounds, to: nil)
            guard frame.width > theme.bounds.width * 0.5, frame.height > 12, frame.height < 240 else { return false }
            return frame.insetBy(dx: -1, dy: -1).contains(point)
        }
        private static func hit(_ point: NSPoint, window: NSWindow) -> NSView? {
            window.contentView?.superview?.hitTest(point)
        }
        /// Toolbar buttons and the search field keep the click. The title text does not.
        private static func passes(_ view: NSView?, window: NSWindow, point: NSPoint) -> Bool {
            for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = window.standardWindowButton(kind), !button.isHidden else { continue }
                let frame = button.convert(button.bounds, to: nil).insetBy(dx: -3, dy: -3)
                if frame.contains(point) { return true }
            }
            var current = view
            var steps = 0
            while let candidate = current, steps < 12 {
                steps += 1
                let name = NSStringFromClass(type(of: candidate))
                if name.contains("ToolbarItemHostingView") || name.contains("SearchField") { return true }
                if candidate is NSButton || candidate is NSSegmentedControl || candidate is NSPopUpButton || candidate is NSSearchField {
                    return true
                }
                if let field = candidate as? NSTextField, field.isEditable { return true }
                if name.contains("TitleView") || name.contains("Titlebar") { return false }
                current = candidate.superview
            }
            return false
        }
    }
}
#endif

private struct LibrarySessionView:View {
    @ObservedObject var model:AppModel
    var body:some View {
        Group {
            if model.session == nil && !model.offlineAccess { LoginView(model:model) }
            else {
                LibraryView(model:model)
                    .environmentObject(model.people)
                    .onChange(of: model.store.root.path + (model.session?.sessionToken ?? "") + String(model.isLocalWorkspace), initial: true) {
                        model.people.configure(root: model.store.root, client: model.client, local: model.isLocalWorkspace)
                    }
                    .onDisappear { model.people.lock() }
            }
        }
        .tint(LibraryPalette.pine)
        .background(LibraryPalette.paper)
        .preferredColorScheme(model.colorScheme)
        .toolbarColorScheme(model.colorScheme == .dark ? .dark : model.colorScheme == .light ? .light : nil, for: .automatic)
        #if os(macOS)
        .background(MacTitlebarGestures())
        #endif
    }
}

struct LoginView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        ScrollView {
          VStack(spacing: 18) {
            Image("BookHouse")
                .resizable()
                .scaledToFit()
                .frame(width: 76, height: 76)
                .accessibilityLabel("TokenLibrary")
                .printEntrance(0, hinge: true)
            Text("家庭图书馆").font(.custom("Songti SC Bold", size: 32)).printEntrance(1)
            Text("在 Mac 和 iPhone 上接着读").foregroundStyle(LibraryPalette.muted).printEntrance(2)
            if let home = model.homeServer {
                VStack(spacing: 7) {
                    Label("家庭 Wi-Fi 同步", systemImage: "wifi").font(.headline)
                    Text(home.address).font(.callout).textSelection(.enabled)
                    Text("请和 Mac 连接同一 Wi-Fi，并允许访问本地网络。")
                        .font(.caption).foregroundStyle(LibraryPalette.muted)
                }.padding(14).frame(maxWidth: .infinity)
                    .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 12))
            } else {
                TextField("服务器地址", text: $model.server)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled().disabled(model.connectionBusy)
            }
            if let login = model.homeLogin {
                Label("使用这台 Mac 登录 · \(login.username)", systemImage: "key.fill")
                    .font(.callout).foregroundStyle(LibraryPalette.muted)
            } else {
                TextField("账号", text: $model.username).textFieldStyle(.roundedBorder).disabled(model.connectionBusy)
                SecureField("密码", text: $model.password).textFieldStyle(.roundedBorder).disabled(model.connectionBusy)
            }
            HStack(spacing: 10) {
                Button("测试连接") { model.testConnection() }
                    .buttonStyle(InkButtonStyle())
                    .disabled(model.connectionBusy)
                Button(model.connectionError == nil ? "登录" : "重试登录") { model.beginLogin() }
                    .buttonStyle(InkButtonStyle(prominent: true))
                    .disabled(model.connectionBusy)
            }
            if model.connectionBusy && model.credentialNotice == nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在连接…")
                    Button("取消") { model.cancelConnection() }
                }
            }
            CredentialWaitingNotice(model: model)
            Button(model.isLocalWorkspace ? "只在这台设备上使用" : "离线查看已保存的书库") { model.useOffline() }
                .buttonStyle(InkButtonStyle())
            Text("登录后，Mac 和 iPhone 会同步同一份资料库。")
                .font(.caption).foregroundStyle(LibraryPalette.muted)
            if model.isLocalWorkspace && model.documents.contains(where: { $0.state == "active" && $0.kind != .folder }) {
                Text("这台设备上已有资料。登录后进入已同步的资料库；原来的仍可从「只在这台设备上使用」打开，也可在设置里复制过去。")
                    .font(.caption).foregroundStyle(LibraryPalette.muted)
            }
            if model.homeLogin == nil {
                Text("测试连接不会发送密码。")
                    .font(.caption).foregroundStyle(LibraryPalette.muted)
                Text("不提供注册").font(.footnote).foregroundStyle(LibraryPalette.muted)
            } else {
                Text("登录信息保存在这台 Mac 的钥匙串中。退出登录后暂停自动登录。")
                    .font(.caption).foregroundStyle(LibraryPalette.muted)
            }
            if !model.banner.isEmpty {
                Text(model.banner).foregroundStyle(LibraryPalette.muted).font(.footnote)
            }
            if let error = model.connectionError {
                Text(error).foregroundStyle(.red).font(.footnote).textSelection(.enabled)
            }
        }
        .padding(24)
        .frame(maxWidth: 420)
        .foregroundStyle(LibraryPalette.ink)
        .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(LibraryPalette.paper)
    }
}

private struct CredentialWaitingNotice: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if let notice = model.credentialNotice {
            HStack(alignment: .top) {
                ProgressView().controlSize(.small)
                Text(notice).foregroundStyle(LibraryPalette.muted).frame(maxWidth: .infinity, alignment: .leading)
                Button("停止等待") { model.cancelConnection() }
            }
            .font(.caption)
        }
    }
}

/// One request owns the system picker until completion or explicit cancellation.
/// SwiftUI may dismiss its binding before delivering the selected URLs.
struct LibraryImportPickerState {
    enum Mode {
        case files, markdownFolder
        var allowedContentTypes: [UTType] { self == .files ? [.epub, .pdf, .plainText] : [.folder] }
    }
    struct Request: Identifiable {
        let id = UUID()
        let mode: Mode
        let store: DocumentStore
        let parentID: String
        let destination: String
        func isCurrent(store: DocumentStore, parentID: String) -> Bool {
            self.store === store && self.parentID == parentID
        }
    }
    enum Selection: Equatable { case file(URL), markdownFolder(URL) }
    struct Completion {
        let request: Request
        let result: Result<Selection?, Error>
    }
    private(set) var request: Request?
    var isPresented = false

    mutating func present(_ mode: Mode, store: DocumentStore, parentID: String, destination: String? = nil) {
        guard request == nil else { return }
        request = Request(mode: mode, store: store, parentID: parentID, destination: destination ?? parentID)
        isPresented = true
    }
    mutating func complete(_ result: Result<[URL], Error>, requestID: UUID?, store: DocumentStore, parentID: String) -> Completion? {
        guard let request, request.id == requestID else { return nil }
        reset()
        guard request.isCurrent(store: store, parentID: parentID) else { return nil }
        let routed: Result<Selection?, Error>
        switch result {
        case .success(let urls):
            routed = .success(urls.first.map { request.mode == .files ? .file($0) : .markdownFolder($0) })
        case .failure(let error):
            let cocoa = error as NSError
            if error is CancellationError || (cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSUserCancelledError) {
                routed = .success(nil)
            } else { routed = .failure(error) }
        }
        return Completion(request: request, result: routed)
    }
    mutating func cancel(requestID: UUID?) {
        guard request?.id == requestID else { return }
        reset()
    }
    mutating func reset() { isPresented = false; request = nil }
}

#if os(macOS)
private struct LibrarySettingsKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

extension FocusedValues {
    var librarySettings: Binding<Bool>? {
        get { self[LibrarySettingsKey.self] }
        set { self[LibrarySettingsKey.self] = newValue }
    }
}
#endif

struct LibraryView: View {
    @ObservedObject var model: AppModel
    @StateObject private var acquisition = ExternalAcquisitionStore()
    @Environment(\.horizontalSizeClass) private var shelfWidth
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var settingsPresented = false
    @State private var notesBook: LibraryDocument?
    @State private var returnBookID: String?
    @State private var trashTarget: LibraryDocument?
    @State private var importPicker = LibraryImportPickerState()
    @State private var markdownFolder:URL?
    @State private var folderCandidates:[URL]=[]
    @State private var folderAccessing=false
    @State private var folderImportRequest: LibraryImportPickerState.Request?
    private var openDocument: LibraryDocument? {
        guard let document = model.selected, document.kind != .folder else { return nil }
        return document
    }
    private var libraryNoticeVisible: Bool {
        !model.unresolvedDocuments.isEmpty || model.libraryNotice != nil
            || (!model.query.isEmpty && model.searchCoverage != nil && model.selectedId == nil)
            || model.localOperationError != nil
            || model.credentialNotice != nil
            || model.connectionError != nil
    }
    private var mainSurface: some View {
      return VStack(spacing:0) {
        NavigationStack {
          ZStack {
            let document = openDocument
            FamilyShelf(model: model, acquisition: acquisition, active: document == nil, add: { parent in
                Menu("导入文件") {
                    Button("EPUB、PDF 或 Markdown") { beginImport(.files, into: parent) }
                    Button("带附件的笔记") { beginImport(.markdownFolder, into: parent) }
                }
            }, settings: { settingsPresented = true }, actions: docMenu)
            .id(ObjectIdentifier(model.store))
            .animation(reduced ? nil : LibraryMotion.glide) { shelf in
                shelf.scaleEffect(document == nil || reduced ? 1 : 0.966)
                    .opacity(document == nil ? 1 : 0)
            }
            .allowsHitTesting(document == nil)
            .accessibilityHidden(document != nil)
            .disabled(document != nil)
            if let document { readingSurface(document).modifier(ReadingEntrance()) }
          }
          #if os(iOS)
          .toolbar(openDocument == nil ? .hidden : .visible, for: .navigationBar)
          #endif
          .background(LibraryPalette.paper)
        }
        if libraryNoticeVisible {
            VStack(alignment: .leading, spacing: 6) {
                if let message = model.libraryNotice {
                    HStack {
                        Text(message)
                        Spacer()
                        Button { model.banner = "" } label: {
                            Image(systemName: "xmark.circle")
                        }.accessibilityLabel("关闭提示")
                    }
                }
                if !model.unresolvedDocuments.isEmpty {
                    Text("\(model.unresolvedDocuments.count) 项旧资料的目录位置待恢复。可在根目录查看和导出，原内容和未提交操作已保留。")
                        .foregroundStyle(LibraryPalette.muted)
                }
                if !model.query.isEmpty,let coverage=model.searchCoverage { Text(coverage.summary).foregroundStyle(LibraryPalette.muted).accessibilityLabel(coverage.summary) }
                if let error = model.localOperationError {
                    HStack(alignment:.top) {
                        Text(error).foregroundStyle(.red).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                        Button { model.dismissLocalOperationError() } label: {
                            InkGlyph(name: "xmark.circle").frame(width: 16, height: 16)
                        }.accessibilityLabel("关闭本地操作错误提示")
                    }
                }
                CredentialWaitingNotice(model: model)
                if let error = model.connectionError {
                    HStack(alignment: .top) {
                        Text(error).foregroundStyle(.red).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        if model.session != nil {
                            Button("重试") { model.requestSync() }.disabled(model.syncing)
                        }
                    }
                }
            }
            .font(.caption).padding(12).background(.regularMaterial)
            .printEntrance()
            }
        }
    }

    private var importerSurface: some View {
        let pickerRequest = importPicker.request
        return mainSurface
        .fileImporter(isPresented: $importPicker.isPresented,
                      allowedContentTypes: pickerRequest?.mode.allowedContentTypes ?? LibraryImportPickerState.Mode.files.allowedContentTypes,
                      allowsMultipleSelection: false,
                      onCompletion: { result in completeImport(result, requestID: pickerRequest?.id) },
                      onCancellation: { importPicker.cancel(requestID: pickerRequest?.id) })
        .onChange(of: ObjectIdentifier(model.store)) { _, _ in
            importPicker.reset(); finishFolderImport(); acquisition.reset()
        }
        .onDisappear { importPicker.reset(); finishFolderImport() }
        #if os(macOS)
        .focusedSceneValue(\.librarySettings, openDocument == nil ? $settingsPresented : nil)
        #endif
    }

    private var notesSurface: some View {
        importerSurface
        .sheet(item: $notesBook) { book in
            NavigationStack {
                Form {
                    BookNotes(book: book, documents: model.documents, store: model.store, onChange: model.catalogChanged) { note in
                        notesBook = nil
                        returnBookID = book.id
                        model.openDocument(note)
                    }
                }.formStyle(.grouped)
                .navigationTitle(book.catalogTitle)
                .toolbar { Button("完成") { notesBook = nil } }
            }.frame(minWidth: 310, idealWidth: 490, minHeight: 360, idealHeight: 560)
        }
        .onChange(of: model.store.root) { notesBook = nil; returnBookID = nil }
        .sheet(isPresented: $settingsPresented) {
            SettingsSheet(model: model, acquisition: acquisition)
        }
    }

    private var fileSurface: some View {
        notesSurface
        .sheet(isPresented:Binding(get:{markdownFolder != nil},set:{if !$0 { finishFolderImport() }})) {
            NavigationStack {
                List {
                    Text("选择一篇笔记。笔记引用的图片和音频会一并复制，原文件保持原样。")
                        .font(.callout).foregroundStyle(LibraryPalette.muted)
                    ForEach(folderCandidates,id:\.self) { file in
                        Button {
                            if let folderImportRequest, folderImportRequest.isCurrent(store:model.store,parentID:model.currentFolder) {
                                model.importFile(url:file, into:folderImportRequest.destination, openAfterImport:false)
                            }
                            finishFolderImport()
                        } label: {
                            Text(file.lastPathComponent).frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.navigationTitle("导入含附件的笔记")
                    .toolbar { Button("取消") { finishFolderImport() } }
            }.frame(minWidth:320,minHeight:400)
        }
        .sheet(isPresented:Binding(get:{model.moveTarget != nil},set:{if !$0 { model.moveTarget=nil }})) {
            if let moving=model.moveTarget {
                MoveDocumentView(document:moving,model:model)
            }
        }
    }

    var body: some View {
        fileSurface
        .fileExporter(isPresented: $model.exportPresented, document: model.exportFile,
                      contentType: model.exportType, defaultFilename: model.exportName) { result in
            switch result {
            case .success: model.banner = "文件已导出。"; model.dismissLocalOperationError(for:"导出")
            case .failure(let error): model.reportLocal("导出", error: error)
            }
        }
        .alert("移入回收站？", isPresented: Binding(get: { trashTarget != nil }, set: { if !$0 { trashTarget = nil } }), presenting: trashTarget) { doc in
            Button("取消", role: .cancel) {}
            Button("移入回收站", role: .destructive) { model.delete(doc) }
        } message: { doc in
            let total = model.documents.filter { $0.state == "active" && $0.catalog.noteHome == .book(doc.id) }.count
            Text(total == 0 ? "「\(doc.name)」将移入回收站，可在回收站恢复。" : "书中的 \(total) 篇笔记会保留在「未分类」。恢复书后，尚未移走的笔记会回到书中。")
        }
        .alert("重命名", isPresented: Binding(
            get: { model.renameTarget != nil },
            set: { if !$0 { model.renameTarget = nil } }
        )) {
            TextField("名称", text: $model.renameDraft)
            Button("取消", role: .cancel) { model.renameTarget = nil }
            Button("确定") { model.commitRename() }
        } message: {
            Text(model.renameTarget?.kind == .folder ? "文件夹名称" : "文档名称（扩展名会自动补全）")
        }
        .alert("笔记已导入，请留意链接",isPresented:Binding(get:{model.importNotice != nil},set:{if !$0 { model.importNotice=nil }})) {
            Button("知道了") { model.importNotice=nil }
        } message: { Text(model.importNotice ?? "") }
    }

    private func closeReading() {
        if model.sourceReturnNote != nil { model.returnToReadingNote(); return }
        if let id = returnBookID, let book = model.documents.first(where: { $0.id == id && $0.state == "active" }) {
            returnBookID = nil
            model.openDocument(book)
            notesBook = book
            return
        }
        returnBookID = nil
        model.selectedId = nil
    }

    private var usesBookWorkspace: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    @ViewBuilder
    private func readingSurface(_ document: LibraryDocument) -> some View {
        let needsFile = model.documentNeedsLocalFile(document)
        Group {
            if needsFile {
                VStack(spacing: 12) {
                    if let message = model.openDownloadError {
                        Text("这一本没有下载下来。").font(.headline)
                        Text(message).font(.callout).foregroundStyle(LibraryPalette.muted).multilineTextAlignment(.center)
                        Button("重试") { Task { await model.materializeOpenedDocument(document.id) } }
                            .buttonStyle(InkButtonStyle())
                    } else {
                        if let progress = model.openProgress {
                            ProgressView(value: progress).frame(maxWidth: 240)
                                .animation(reduced ? nil : LibraryMotion.touch, value: progress)
                            Text(progress == 1 ? "正在校验文件…" : "正在下载 · \(Int(progress * 100))%")
                                .inkNumber(Int(progress * 100))
                        } else {
                            ProgressView()
                            Text("正在下载这一本…").font(.subheadline)
                        }
                    }
                }
                .padding(24)
            } else if document.kind.isBookFile {
                #if os(macOS)
                BookWorkspace(book: document, model: model, store: model.store, close: closeReading)
                #else
                if document.kind == .epub {
                    EPUBReader(document: document, model: model, store: model.store)
                        .id(document.originalBlobID)
                } else {
                    PDFReaderView(documentId: document.id, model: model, store: model.store)
                }
                #endif
            } else {
                EditorScreen(docId: document.id, model: model, store: model.store, close: closeReading)
            }
        }
        .id(model.store.root.path + "/" + document.id)
        .task(id: needsFile ? (document.pdfBlobId ?? document.id) : nil) {
            if needsFile { await model.materializeOpenedDocument(document.id) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LibraryPalette.paper)
        .toolbar {
            if document.kind == .md {
                ToolbarItem(placement: .primaryAction) {
                    PeopleHintButton(document: document) { (try? model.store.loadDocument(id: document.id)?.markdown) ?? document.markdown }
                }
            }
            #if os(iOS)
            if document.kind.isBookFile {
                ToolbarItem(placement: .primaryAction) {
                    Button { notesBook = document } label: { Label("随书笔记", systemImage: "square.and.pencil") }.help("随书笔记")
                }
            }
            #endif
            if !document.kind.isBookFile || needsFile || !usesBookWorkspace {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: closeReading) {
                        if shelfWidth == .compact {
                            InkGlyph(name: "chevron.left").frame(width: 18, height: 18)
                        } else {
                            Label("返回", systemImage: "chevron.left")
                        }
                    }
                    .accessibilityLabel("返回资料库")
                }
            }
        }
    }

    private func beginImport(_ mode: LibraryImportPickerState.Mode, into parent: String) {
        guard markdownFolder == nil else { return }
        importPicker.present(mode, store: model.store, parentID: model.currentFolder, destination: parent)
    }

    private func completeImport(_ result: Result<[URL], Error>, requestID: UUID?) {
        guard let completion = importPicker.complete(result, requestID: requestID, store: model.store, parentID: model.currentFolder) else { return }
        switch completion.result {
        case .success(.file(let url)):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            model.importFile(url: url, into: completion.request.destination, openAfterImport: false)
        case .success(.markdownFolder(let folder)):
            let scoped = folder.startAccessingSecurityScopedResource()
            do {
                let candidates = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
                    .filter { ["md", "markdown"].contains($0.pathExtension.lowercased()) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                guard !candidates.isEmpty else {
                    if scoped { folder.stopAccessingSecurityScopedResource() }
                    model.reportLocal("导入", error: MarkdownImportError.unreadable("所选文件夹中没有 Markdown 文件")); return
                }
                folderAccessing = scoped; folderCandidates = candidates
                folderImportRequest = completion.request; markdownFolder = folder
            } catch {
                if scoped { folder.stopAccessingSecurityScopedResource() }
                model.reportLocal("读取文件夹", error: error)
            }
        case .success(nil): break
        case .failure(let error): model.reportLocal("导入", error: error)
        }
    }

    private func finishFolderImport() {
        if folderAccessing,let markdownFolder { markdownFolder.stopAccessingSecurityScopedResource() }
        folderAccessing=false;markdownFolder=nil;folderCandidates=[];folderImportRequest=nil
    }

    @ViewBuilder
    func docMenu(_ doc: LibraryDocument) -> some View {
        if doc.kind != .pdf && !doc.isNotebookItem { Button("重命名") { model.beginRename(doc) } }
        if doc.kind == .folder { Menu("颜色") {
            ForEach(ShelfSwatch.all, id: \.hex) { swatch in
                Button(doc.catalog.shelfColor == CatalogMetadata.normalizedShelfColor(swatch.hex) ? "✓ \(swatch.title)" : swatch.title) {
                    model.setShelfColor(doc, swatch.hex)
                }
            }
        } }
        if !doc.isNotebookItem { Button("移动到…") { model.moveTarget=doc } }
        if doc.kind == .md { Button("导出 Markdown 与附件") { model.prepareExport(doc) } }
        if doc.kind == .epub { Button("导出 EPUB 原件") { model.prepareExport(doc) } }
        if doc.kind == .pdf { Button("导出含批注 PDF") { model.prepareExport(doc) } }
        Button("移入回收站…", role: .destructive) { trashTarget = doc }
    }
}

struct ShelfSwatch {
    let hex: String
    let title: String
    static let all: [ShelfSwatch] = [
        .init(hex: "", title: "默认"),
        .init(hex: "#8C3A4A", title: "绛红"),
        .init(hex: "#A65D3F", title: "赭石"),
        .init(hex: "#3E6B4F", title: "松绿"),
        .init(hex: "#3A5F8C", title: "海蓝"),
        .init(hex: "#8A6A32", title: "麦金"),
        .init(hex: "#6B4C7A", title: "暮紫"),
    ]
}

func shelfTint(_ hex: String) -> Color? {
    let normalized = CatalogMetadata.normalizedShelfColor(hex)
    guard normalized.count == 7, let value = UInt32(normalized.dropFirst(), radix: 16) else { return nil }
    return Color(
        red: Double((value >> 16) & 0xff) / 255,
        green: Double((value >> 8) & 0xff) / 255,
        blue: Double(value & 0xff) / 255
    )
}

/// Animate just the composited sheet. The document is mounted immediately and
/// is free to flush or unmount as soon as the reader closes.
private struct ReadingEntrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var ready = false

    func body(content: Content) -> some View {
        content
            .offset(x: ready || reduced ? 0 : 28)
            .scaleEffect(ready || reduced ? 1 : 0.978, anchor: .trailing)
            .opacity(ready || reduced ? 1 : 0)
            .animation(reduced ? nil : LibraryMotion.glide, value: ready)
            .onAppear { ready = true }
    }
}

struct MoveDocumentView:View {
    let document:LibraryDocument
    @ObservedObject var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var tree = FolderIndex()
    @State private var query = ""
    @State private var destinations: [LibraryDocument] = []
    @State private var treeRevision: Int?
    private struct Request: Equatable { let revision: Int; let query: String }
    private func path(_ folder: LibraryDocument) -> String {
        tree.path(to: folder.parentId).map { tree.folders[$0]?.name ?? model.rootTitle($0) }.joined(separator: "  /  ")
    }
    var body:some View {
        NavigationStack {
            List {
                Button { performMove(model.rootFor(document.parentId)) } label: {
                    Label("资料库根目录", ink: "books.vertical")
                        .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                }
                    .buttonStyle(.plain)
                    .disabled(document.parentId == model.rootFor(document.parentId))
                if treeRevision == nil { ProgressView() }
                if treeRevision != nil && !query.isEmpty && destinations.isEmpty { Text("没有匹配的文件夹") }
                ForEach(destinations,id:\.id) { folder in
                    Button {
                        performMove(folder.id)
                    } label: {
                        VStack(alignment:.leading) {
                            Label(folder.name, ink: "folder")
                            Text(path(folder)).font(.caption).foregroundStyle(LibraryPalette.muted)
                        }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(folder.id == document.parentId)
                }
                if let error=model.localOperationError { Text(error).foregroundStyle(.red) }
            }
            .searchable(text: $query, prompt: "搜索文件夹名称或路径")
            .task(id: Request(revision: model.shelfRevision, query: query)) {
                let current = query, source = document
                let docs = model.documents, roots = model.savedRoots, revision = model.shelfRevision
                let cached = treeRevision == revision ? tree : nil
                let work = Task.detached(priority: .userInitiated) {
                    let index = cached ?? FolderIndex(docs, roots: roots)
                    return (index, index.moveTargets(for: source, matching: current))
                }
                let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard !Task.isCancelled else { return }
                tree = result.0
                destinations = result.1
                treeRevision = revision
            }
            .navigationTitle("移动“\(document.name)”")
            .toolbar { Button("取消") { dismiss() } }
        }.frame(minWidth:320,minHeight:420)
    }
    func performMove(_ parent:String) { if model.move(document,to:parent) { dismiss() } }
}

struct EditorScreen: View {
    let docId: String
    @ObservedObject var model: AppModel
    let store:DocumentStore
    let close: () -> Void
    @State private var trash: LibraryDocument?
    @State private var editorHandle=EditorBridgeHandle()
    @State private var inspecting = false
    @State private var stickyPresented = false
    var doc: LibraryDocument? {
        if model.selectedId == docId { return model.selected }
        return model.documents.first(where: { $0.id == docId })
    }
    var body: some View {
        Group {
            if let doc {
                VStack(spacing:0) {
                  if doc.catalog.archived {
                    HStack {
                        Label("已归档 · 阅读模式", ink: "archivebox")
                        Spacer()
                        Button("继续编辑") {
                            editorHandle.flush { saved in
                                guard saved else { return }
                                do {
                                    _ = try store.setCatalogArchived(id:doc.id,archived:false)
                                    if store === model.store { model.catalogChanged() }
                                } catch { model.reportLocal("恢复笔记编辑",error:error) }
                            }
                        }
                    }.font(.callout).padding(12).background(.regularMaterial)
                  }
                  EditorWebView(docId:doc.id,markdown:doc.markdown,store:store,handle:editorHandle,readOnly:doc.catalog.archived,searchText:model.navigationSearch,
                              onPersist:{ if $0 === model.store { model.noteEditorAutosave() } },
                              onError:{ if store === model.store { model.reportLocal("保存笔记",message:$0) } },onOpenLink:model.openDocumentLink)
                }
                .navigationTitle(doc.catalogTitle)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    if let note=model.sourceReturnNote {
                        Button { editorHandle.flush { if $0 { model.returnToReadingNote() } } } label: { Label("返回笔记", ink: "arrow.uturn.backward") }
                            .help(note.catalogTitle)
                    }
                    Menu {
                        Button("笔记详情") { inspecting = true }
                        #if canImport(UIKit)
                        Button("便签与语音编辑") { editorHandle.flush { if $0 { stickyPresented=true } } }
                            .disabled(doc.catalog.archived)
                        #endif
                        Button("重命名") { model.beginRename(doc) }
                        Button("移动到…") {
                            editorHandle.flush { saved in
                                guard saved, store === model.store, model.selectedId == doc.id else { return }
                                model.moveTarget = doc
                            }
                        }
                        Button("导出") { editorHandle.flush { if $0 { model.prepareExport(doc) } } }
                        if doc.catalog.noteHome?.kind == .book && !doc.catalog.archived {
                            Divider()
                            DeleteBookNoteButton {
                                editorHandle.flush { saved in
                                    guard saved, store === model.store, model.selectedId == doc.id else { return }
                                    trash = doc
                                }
                            }
                        }
                    } label: { InkGlyph(name: "ellipsis.circle").frame(width: 22, height: 22) }
                    .accessibilityLabel("笔记操作").help("笔记操作")
                }
                .modifier(BookNoteTrash(target: $trash, store: store) {
                    close()
                    model.catalogChanged()
                })
                #if canImport(UIKit)
                .sheet(isPresented: $stickyPresented) {
                    NavigationStack {
                        StickyNoteEditor(doc:doc,store:store,onPersist:{ if store === model.store { model.noteEditorAutosave() } },
                                         onRename:{ model.rename(doc,to:$0) },onBeginRename:{ model.beginRename(doc) },onExport:{ model.prepareExport(doc) })
                        .toolbar { Button("完成") { stickyPresented=false } }
                    }
                }
                #endif
                .sheet(isPresented: $inspecting) {
                    NavigationStack {
                        CatalogInspectorView(document: doc, documents: model.documents, store: model.store,
                                             onChange: model.catalogChanged, onOpen: model.openDocument,
                                             onOpenSource: model.openSource, currentDeviceID: model.deviceId, onEPUBSource: model.openEPUBSource)
                    }
                    .frame(minWidth: 320, minHeight: 450)
                }
            } else { InkUnavailable(title: "文档不可用", symbol: "doc", message: "返回资料库查看其他文档。") { EmptyView() } }
        }
    }
}

#if canImport(UIKit)
typealias ViewRepresentable = UIViewRepresentable
#else
typealias ViewRepresentable = NSViewRepresentable
#endif

struct PDFReaderView: View {
    private enum ReaderField: Hashable { case page, search }
    @FocusState private var focusedField: ReaderField?
    let documentId: String
    @ObservedObject var model: AppModel
    let store:DocumentStore
    @State private var pdfDoc: PDFDocument?
    @StateObject private var handle = PDFViewHandle()
    @StateObject private var markPicker = PDFMarkPicker()
    @State private var removal: RemovedMark?
    private struct RemovedMark: Identifiable {
        let id = UUID()
        let source: UUID
        let records: [PDFTextAnnotation]
    }
    @State private var showFind = false
    @State private var focusedReading = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasSelection = false
    @State private var commentPresented = false
    @State private var commentDraft = ""
    @State private var commentAnchors: [PDFTextAnnotation] = []
    @State private var commentSource: UUID?
    @State private var hint = ""
    @State private var annotationsPresented = false
    @State private var inspectorPresented = false
    @State private var excerptPresented = false
    @State private var excerptQuote = ""
    @State private var excerptComment = ""
    @State private var targetNoteID = ""
    @State private var noteSelectionPresented = false
    @State private var pageNumber = 1
    @State private var pageInput = "1"
    @State private var pageInputError:String?
    @State private var fileHash: String?
    @State private var searchText = ""
    @State private var searchMatches: [PDFSelection] = []
    @State private var pendingSearch = false
    @State private var originalTextIndex: PDFOriginalTextIndex?
    @State private var matchIndex = 0
    @State private var readingState = PDFReadingState()
    @State private var initialPage = 0
    @State private var loadedSourceID = ""
    @State private var annotationDocument: LibraryDocument?
    @State private var excerptPage = 0
    @State private var excerptFileHash: String?
    @State private var excerptOperationID=UUID().uuidString.lowercased()
    var sourceIdentity:String { document.map(PDFReadingSource.identity(for:)) ?? "" }
    var sourceIsCurrent:Bool { model.selectedId == documentId && store === model.store && loadedSourceID == sourceIdentity && pdfDoc != nil }
    var document: LibraryDocument? { model.documents.first(where: { $0.id == documentId }) }
    var noteCandidates: [CatalogSelectionCandidate] {
        guard let document else { return [] }
        return CatalogDocumentSelection.candidates(in:model.documents,source:document,purpose:.excerptNote,inventory:try? store.legacyLibraryInventory())
    }
    var annotations: [PDFTextAnnotation] {
        guard let document else { return [] }
        return (try? JSONDecoder().decode([PDFTextAnnotation].self, from: Data(document.annotationsJSON.utf8))) ?? []
    }
    var totalPages:Int { pdfDoc?.pageCount ?? 0 }
    var body: some View {
        Group {
            if let document {
                readerContent
                    .navigationTitle(document.catalogTitle)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar { readerToolbar(document) }
                    #if os(macOS)
                    .focusedSceneValue(\.pdfReader, readerActions)
                    .preference(key: ReadingLinkKey.self, value: fileHash.flatMap {
                        ReadingLink(bookID: documentId, title: document.catalogTitle, page: pageNumber, hash: $0)
                    })
                    #endif
                    .alert("添加批注",isPresented:$commentPresented) {
                        TextField("写下你的想法",text:$commentDraft)
                        Button("取消",role:.cancel) {}
                        Button("保存",action:addComment).disabled(commentDraft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    } message: {
                        if let first = commentAnchors.first { Text("第 \(first.pageIndex + 1) 页") }
                    }
                    .sheet(isPresented:$annotationsPresented) { annotationsSheet }
                    .sheet(isPresented:$inspectorPresented) { inspectorSheet(document) }
                    .sheet(isPresented:$excerptPresented) { excerptSheet }
                    .task(id:sourceIdentity) { hasSelection = false; await loadPDF() }
                    .onReceive(NotificationCenter.default.publisher(for: .PDFViewSelectionChanged)) { event in
                        guard let view = event.object as? PDFView, view === handle.view else { return }
                        hasSelection = !(view.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    }
                    .onChange(of:document.annotationsJSON) { _,_ in
                        markPicker.dismiss()
                        if sourceIsCurrent,let pdfDoc { PDFExport.replaceManaged(in:pdfDoc,annotations:annotations,currentPDFBlobId:document.pdfBlobId) }
                    }
                    .onChange(of:document.catalog.readingPositions) { _,positions in
                        readingState.refresh(positions:positions,deviceID:model.deviceId)
                    }
                    .onChange(of:model.pdfNavigationRequest) { _,request in
                        guard let request,sourceIsCurrent,let source=readingState.source,request.matches(source) else { return }
                        if goTo(request.pageIndex) { model.consumePDFNavigation(request) }
                    }
            } else { Text("文档不可用") }
        }
    }
    private var readerContent:some View {
        VStack(spacing:0) {
            if !focusedReading && pdfDoc != nil {
                readerControls
                if showFind { pdfSearchControls }
            }
            if let pageInputError { Text(pageInputError).font(.callout).foregroundStyle(.red).padding(.horizontal,10).padding(.bottom,8).accessibilityIdentifier("pdf-page-input-error") }
            if let position=readingState.suggestion { resumeControls(position) }
            if annotations.contains(where: { $0.needsPlacementReview(for:document?.pdfBlobId) }) {
                HStack {
                    Text("原文件已变化，旧批注保留在列表中，位置需要重新核对。")
                    Button("查看待核对批注") { annotationDocument=document;annotationsPresented=true }
                }.font(.caption).padding(8)
            }
            if !hint.isEmpty && !hint.hasPrefix("已保存") {
                Text(hint).font(.footnote).foregroundStyle(LibraryPalette.muted).padding(8)
            }
            pdfCanvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if markPicker.pick != nil && sourceIsCurrent {
                        PDFPickedMarkOverlay(picker: markPicker, records: annotations, blob: document?.pdfBlobId, remove: removeMark)
                    }
                }
                .overlay {
                    if pdfDoc == nil && hint.isEmpty { ProgressView("正在打开 PDF…") }
                }
                .overlay(alignment: .bottomTrailing) {
                    if focusedReading {
                        Button { setFocus(false) } label: {
                            HStack {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                Text("\(pageNumber) / \(totalPages)").monospacedDigit()
                            }
                            .font(.callout.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                        }.buttonStyle(.plain).help("退出专注阅读").accessibilityLabel("退出专注阅读")
                            .keyboardShortcut(.cancelAction).padding(16)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let removal {
                        HStack(spacing: 14) {
                            Text(removal.records.first?.type == "highlight" ? "已删除高亮" : "已删除批注")
                            Button("撤销") { restoreMark(removal) }.buttonStyle(.plain).fontWeight(.bold)
                        }
                        .font(.callout).foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 11)
                        .background(LibraryPalette.evergreen, in: Capsule()).padding(18)
                        .task(id: removal.id) {
                            try? await Task.sleep(for: .seconds(6))
                            if !Task.isCancelled, self.removal?.id == removal.id { self.removal = nil }
                        }
                    } else if hint.hasPrefix("已保存") {
                        Text(hint).font(.callout).foregroundStyle(.white)
                            .padding(.horizontal,16).padding(.vertical,10)
                            .background(LibraryPalette.evergreen, in: Capsule()).padding(18)
                            .opacity(markPicker.pick == nil ? 1 : 0)
                            .allowsHitTesting(false).transition(.opacity)
                            .task(id: hint) {
                                try? await Task.sleep(for: .seconds(2.5))
                                if !Task.isCancelled { hint = "" }
                            }
                    }
                }
        }
        .background(LibraryPalette.panel)
        .background {
            #if os(macOS)
            // These commands remain reachable with the controls tucked away.
            ZStack {
                Button("舒适阅读") { handle.choose(.comfortable) }.keyboardShortcut("0")
                Button("实际大小") { handle.setScale(1) }.keyboardShortcut("1")
                Button("放大") { handle.step(increase: true) }.keyboardShortcut("+")
                Button("查找") { openFind() }.keyboardShortcut("f")
                if focusedReading {
                    Button("放大") { handle.step(increase: true) }.keyboardShortcut("=")
                    Button("缩小") { handle.step(increase: false) }.keyboardShortcut("-")
                }
            }.frame(width: 0, height: 0).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            #endif
        }
    }
    private var pdfCanvas: PDFKitView {
        var canvas = PDFKitView(pdfDoc: $pdfDoc, handle: handle, initialPage: initialPage, onPageChange: { doc, index in
            if index != pageNumber - 1 { pageChanged(doc, index) }
        }, onInstalled: installedPDF, markPicker: markPicker)
        #if os(macOS)
        canvas.actions = readerActions
        #endif
        return canvas
    }
    #if os(macOS)
    private var readerActions: PDFReaderActions? {
        guard sourceIsCurrent, !commentPresented, !excerptPresented, !annotationsPresented, !inspectorPresented else { return nil }
        return PDFReaderActions(canMark: hasSelection && selectedPagesHaveOriginalText, focused: focusedReading,
                                searching: focusedField == .search, removeMark: removeMark) { action, anchor in
            guard sourceIsCurrent else { return }
            (handle.view as? PDFLayoutView)?.dismissBar()
            switch action {
            case .highlight: addHighlight()
            case .comment: beginComment(at: anchor)
            case .excerpt: beginExcerpt()
            case .manage: annotationDocument = document; annotationsPresented = true
            case .jump:
                focusedReading = false
                focusedField = .page
            case .focus: setFocus(!focusedReading)
            }
        }
    }
    #endif
    private var readerControls:some View {
        HStack(spacing: 4) {
            pageControls
            Spacer(minLength: 0)
            PDFZoomTools(handle: handle)
            Spacer(minLength: 0)
            ReaderIconButton(icon: "magnifyingglass", title: "在 PDF 中查找", selected: showFind) {
                if showFind { closeFind() } else { openFind() }
            }
            #if os(macOS)
            ReaderIconButton(icon: "arrow.up.left.and.arrow.down.right", title: "专注阅读") { setFocus(true) }
            #endif
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(LibraryPalette.paper)
        .overlay(alignment: .bottomLeading) {
            if totalPages > 0 {
                ReadingProgress(fraction: Double(pageNumber) / Double(totalPages)).frame(height: 2)
            }
        }
    }
    private var pageControls:some View {
        let first = handle.mode.leadingPage(pageNumber - 1)
        return HStack(spacing: 2) {
            ReaderIconButton(icon: "chevron.left", title: "上一页") { goTo(first - handle.mode.stride) }
                .disabled(first == 0)
            TextField("页码",text:$pageInput).textFieldStyle(.plain)
                .multilineTextAlignment(.center)
                .frame(width: 36, height: 28)
                .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 7))
                .focused($focusedField,equals:.page)
                .accessibilityLabel("前往输入页码")
                #if canImport(UIKit)
                .keyboardType(.numberPad)
                #endif
                .onSubmit(submitPageInput)
            if focusedField == .page {
                ReaderIconButton(icon: "arrow.turn.down.left", title: "前往", action: submitPageInput)
            } else {
                Text("/ \(totalPages)").foregroundStyle(LibraryPalette.muted).padding(.horizontal, 3)
            }
            ReaderIconButton(icon: "chevron.right", title: "下一页") { goTo(first + handle.mode.stride) }
                .disabled(first + handle.mode.stride >= totalPages)
        }
        .font(.system(size: 13, weight: .medium, design: .rounded)).monospacedDigit()
        .fixedSize(horizontal:true,vertical:false)
    }

    private func setFocus(_ focused: Bool) {
        focusedField = nil
        withAnimation(reduceMotion ? nil : LibraryMotion.fade) { focusedReading = focused }
    }
    private func openFind() {
        focusedReading = false
        showFind = true
        focusedField = .search
    }
    private func closeFind() {
        focusedField = nil
        showFind = false
        pendingSearch = false
        searchMatches = []
        handle.view?.clearSelection()
        if hint.hasPrefix("没有找到") { hint = "" }
    }
    private var pdfSearchControls:some View {
        HStack(spacing: 5) {
            TextField("在 PDF 中查找",text:$searchText)
                .textFieldStyle(.plain)
                .focused($focusedField,equals:.search)
                .onSubmit { performFind() }
                .onChange(of: searchText) { _,_ in
                    pendingSearch = false
                    searchMatches = []
                    handle.view?.clearSelection()
                }
                .onAppear { focusedField = .search }
            if searchMatches.isEmpty {
                Button("查找", action:performFind).disabled(searchText.isEmpty)
            } else {
                Text("\(matchIndex+1) / \(searchMatches.count)").font(.caption.monospacedDigit())
                ReaderIconButton(icon: "chevron.up", title: "上一处") { advanceMatch(-1) }
                ReaderIconButton(icon: "chevron.down", title: "下一处") { advanceMatch(1) }
            }
            ReaderIconButton(icon: "xmark", title: "关闭查找", action: closeFind).keyboardShortcut(.cancelAction)
        }
        .padding(.leading, 12).padding(.trailing, 5).padding(.vertical, 2)
        .frame(maxWidth: 520)
        .background(LibraryPalette.paper, in: Capsule())
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
    private func performFind() {
        focusedField = nil
        if searchMatches.isEmpty { findText() } else { advanceMatch(1) }
    }
    private func advanceMatch(_ step: Int) {
        guard !searchMatches.isEmpty else { return }
        matchIndex = (matchIndex + step + searchMatches.count) % searchMatches.count
        showMatch()
    }
    private func resumeControls(_ position:CatalogReadingPosition)->some View {
        HStack {
            Text(position.deviceID == "manual" ? "手动记录在第 \(position.pageIndex+1) 页" : "另一设备读到第 \(position.pageIndex+1) 页")
            Button("继续阅读") { readingState.dismiss(position);goTo(position.pageIndex) }
            Button("保持当前页") { readingState.dismiss(position) }
        }.font(.caption).padding(8)
    }
    @ToolbarContentBuilder private func readerToolbar(_ document:LibraryDocument)->some ToolbarContent {
        ToolbarItemGroup {
            PeopleHintButton(document: document) {
                handle.view?.currentSelection?.string ?? pdfDoc?.page(at: max(0,pageNumber - 1))?.string ?? ""
            }
            if let note=model.sourceReturnNote {
                Button(action: model.returnToReadingNote) { Label("返回笔记", ink: "arrow.uturn.backward") }.help(note.catalogTitle)
            }
            if hasSelection && selectedPagesHaveOriginalText {
                Button("高亮", action: addHighlight)
                    #if os(macOS)
                    .help(PDFCommand.highlight.help)
                    #endif
                Button("摘录", action: beginExcerpt).accessibilityLabel("摘录到笔记")
                    #if os(macOS)
                    .help(PDFCommand.excerpt.help)
                    #endif
            }
            Menu {
                Button("添加批注…") { beginComment() }
                Button("管理批注") { annotationDocument=document;annotationsPresented=true }
            } label: { Label("批注", systemImage: "text.bubble") }
            if !document.catalog.archived {
                let starred = document.catalog.isFavorite
                Button { model.toggleFavorite(document) } label: {
                    Label(starred ? "取消收藏" : "收藏", systemImage: starred ? "star.fill" : "star")
                        .foregroundStyle(starred ? LibraryPalette.ribbon : LibraryPalette.ink)
                }
                .help(starred ? "取消收藏" : "收藏")
            }
            Menu {
                #if os(iOS)
                Button(focusedReading ? "退出专注阅读" : "专注阅读") { setFocus(!focusedReading) }
                #endif
                Button("图书详情") { inspectorPresented=true }
                Button("导出含批注 PDF") { model.prepareExport(document) }
            } label: { InkGlyph(name: "ellipsis.circle").frame(width: 22, height: 22) }
        }
    }
    private var annotationsSheet:some View {
        NavigationStack {
            PDFAnnotationsView(annotations:annotations,currentPDFBlobId:document?.pdfBlobId,onSelect:{ annotation in
                guard !annotation.needsPlacementReview(for:document?.pdfBlobId) else { return }
                annotationsPresented=false;goTo(annotation.pageIndex)
            },onChange:{ base,proposed in
                guard let original=annotationDocument else { return false }
                return model.savePDFAnnotations(document:original,store:store,base:base,proposed:proposed)
            })
            .toolbar { Button("完成") { annotationsPresented=false } }
        }.frame(minWidth:320,minHeight:420)
    }
    private func inspectorSheet(_ document:LibraryDocument)->some View {
        NavigationStack {
            CatalogInspectorView(document:document,documents:model.documents,store:store,
                                 onChange:model.catalogChanged,onOpen:model.openDocument,onOpenSource:model.openSource,currentDeviceID:model.deviceId)
        }.frame(minWidth:320,minHeight:450)
    }
    private var excerptSheet:some View {
        NavigationStack {
            Form {
                Section("原文摘录 · 第 \(excerptPage+1) 页") { Text(excerptQuote).textSelection(.enabled) }
                Section("我的理解") { TextEditor(text:$excerptComment).frame(minHeight:100) }
                Section("保存到") {
                    Button { noteSelectionPresented=true } label: {
                        HStack {
                            VStack(alignment:.leading,spacing:5) {
                                if targetNoteID.isEmpty { Text("新建阅读笔记") }
                                else if let candidate=noteCandidates.first(where:{$0.id == targetNoteID}) {
                                    Text(candidate.title)
                                    Text("文件："+candidate.filename).font(.caption).foregroundStyle(LibraryPalette.muted)
                                    Text(candidate.folderPath).font(.caption).foregroundStyle(LibraryPalette.muted)
                                } else { Text("原选择已不可用，请重新选择") }
                            }
                            Spacer()
                            InkGlyph(name: "chevron.right").frame(width: 12, height: 12).foregroundStyle(LibraryPalette.muted)
                        }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("选择摘录笔记")
                }
            }.navigationTitle("摘录到笔记")
            .toolbar {
                Button("取消") { excerptPresented=false }
                Button("保存摘录",action:saveExcerpt)
                    .disabled(!targetNoteID.isEmpty && !noteCandidates.contains(where:{$0.id == targetNoteID}))
            }
            .sheet(isPresented:$noteSelectionPresented) {
                CatalogDocumentSelectionSheet(purpose:.excerptNote,candidates:noteCandidates,selectedID:targetNoteID) { id in
                    targetNoteID=id;noteSelectionPresented=false
                }
            }
        }.frame(minWidth:320,minHeight:440)
    }
    func loadPDF() async {
        guard model.selectedId == documentId,store === model.store else { return }
        markPicker.dismiss()
        removal = nil
        handle.view?.clearSelection();searchMatches=[];matchIndex=0
        pendingSearch=false;pdfDoc=nil;originalTextIndex=nil;fileHash=nil;loadedSourceID="";hint="";pageInputError=nil
        guard let document,let path=document.pdfPath,let pdf=PDFDocument(url:URL(fileURLWithPath:path)),!pdf.isLocked,pdf.pageCount>0 else {
            readingState=PDFReadingState();hint="这一本的文件还不在手机上。返回资料库后再打开一次。";return
        }
        let identity = sourceIdentity
        let hash = await Task.detached(priority: .userInitiated) {
            try? DocumentStore.catalogFileHash(URL(fileURLWithPath: path))
        }.value
        guard !Task.isCancelled, identity == sourceIdentity, store === model.store, model.selectedId == documentId else { return }
        fileHash = hash
        let zoomKey = PDFZoomSetting.storageKey(workspace: store.root, documentID: document.id,
                                                version: hash ?? document.pdfBlobId ?? document.id)
        handle.prepare(defaults: model.preferences, key: zoomKey)
        let source=PDFReadingSource(identity:sourceIdentity,fileHash:fileHash,pageCount:pdf.pageCount)
        let navigation=model.pdfNavigationRequest
        initialPage=readingState.load(source:source,positions:document.catalog.readingPositions,deviceID:model.deviceId,navigation:navigation)
        if let navigation { model.consumePDFNavigation(navigation) }
        pageNumber=initialPage+1;pageInput=String(pageNumber)
        PDFExport.apply(to:pdf,annotations:annotations,currentPDFBlobId:document.pdfBlobId)
        loadedSourceID=sourceIdentity;pdfDoc=pdf
        var messages:[String]=[]
        if fileHash == nil { messages.append("无法核对 PDF 文件版本，未恢复或记录阅读位置。请重新打开后重试。") }
        else if let navigation,!navigation.matches(source) { messages.append("原文件已变化，未跳转旧页码，请核对原文后定位。") }
        else if !document.catalog.readingPositions.isEmpty,!document.catalog.readingPositions.contains(where:{$0.fileHash == fileHash}) {
            messages.append("已有阅读位置的文件版本无法匹配，未自动恢复旧页码。")
        }
        hint=messages.joined(separator:"\n")
        // Render the verified document immediately. PDFKit objects owned by the
        // view never cross actor boundaries, even during cancellation.
        let work = Task.detached(priority: .utility) { [store] in
            try store.readerPages(for: document)
        }
        do {
            let pages = try await withTaskCancellationHandler { try await work.value }
                onCancel: { work.cancel() }
            guard !Task.isCancelled, sourceIsCurrent, pdfDoc === pdf, pages.count == pdf.pageCount else { return }
            let index = PDFOriginalTextIndex(pages: pages)
            originalTextIndex = index
            if hint.hasPrefix("正在准备文字") { hint = "" }
            if !index.hasText && hint.isEmpty { hint = "这份 PDF 没有文字层，可以阅读和添加文字备注。" }
            if pendingSearch { pendingSearch = false; findText() }
        } catch {
            guard !Task.isCancelled, sourceIsCurrent, pdfDoc === pdf else { return }
            hint = "文字索引暂不可用，仍可阅读和添加备注。"
        }
    }
    func installedPDF(_ installed:PDFDocument) {
        guard installed === pdfDoc,sourceIsCurrent,store === model.store,let source=readingState.source else { return }
        if let request=model.pdfNavigationRequest,request.matches(source) {
            _ = readingState.installed(source:source)
            if goTo(request.pageIndex) { model.consumePDFNavigation(request) }
            return
        }
        if let event=readingState.installed(source:source) { model.savePDFReadingPosition(event,documentID:documentId,store:store) }
    }
    func submitPageInput() {
        switch PDFPageInput.pageIndex(pageInput,totalPages:totalPages) {
        case .failure(let error):
            pageInputError=error.localizedDescription
        case .success(let index):
            guard goTo(index) else { pageInputError="PDF 页面尚未准备好，请稍后重试。";return }
            pageInputError=nil;focusedField=nil
        }
    }
    @discardableResult
    func goTo(_ index:Int)->Bool {
        guard sourceIsCurrent,let pdfDoc,let view=handle.view,view.document === pdfDoc,
              let page=pdfDoc.page(at:min(max(0,index),pdfDoc.pageCount-1)) else { return false }
        view.go(to:page)
        // PDFView emits no page-change notification when navigating to its
        // current page. Explicit navigation must still repair a stale record.
        pageChanged(pdfDoc,pdfDoc.index(for:page))
        pageInputError=nil
        return true
    }
    func pageChanged(_ observedPDF:PDFDocument,_ index:Int) {
        guard observedPDF === pdfDoc,sourceIsCurrent,store === model.store,let source=readingState.source,
              index >= 0,index < source.pageCount else { return }
        if let page = observedPDF.page(at: index) { handle.focus(page) }
        pageNumber=index+1;pageInput=String(pageNumber)
        if let event=readingState.visit(index,source:source) { model.savePDFReadingPosition(event,documentID:documentId,store:store) }
    }
    func addHighlight() {
        guard originalTextIndex != nil else { hint="正在准备文字，请稍后高亮。";return }
        guard sourceIsCurrent,let view=handle.view,let document else { hint="原文件已变化，请等待页面重新载入。";return }
        guard selectedPagesHaveOriginalText else { hint="当前选区没有原文件文字层，请使用文字备注。";return }
        let records=PDFAnnotator.highlight(in:view).map { item in var value=item;value.pdfBlobId=document.pdfBlobId;return value }
        guard !records.isEmpty else { hint="请先选中需要高亮的文字。扫描页可以使用文字备注。";return }
        insertMarks(records, in: document)
    }
    // Freeze page coordinates before the alert takes focus and PDFKit changes its selection.
    private func beginComment(at anchor: PDFTextAnnotation? = nil) {
        guard sourceIsCurrent, let view = handle.view, view.document === pdfDoc,
              let source = readingState.source else { return }
        commentAnchors = anchor.map { [$0] } ?? PDFAnnotator.comment(in: view, text: "")
        guard !commentAnchors.isEmpty else { hint = "请在书页上选择批注位置。"; return }
        commentSource = source.instanceID
        commentDraft = ""
        commentPresented = true
    }
    func addComment() {
        guard sourceIsCurrent, let document, let commentSource, commentSource == readingState.source?.instanceID
        else { hint = "原文件已变化，请重新选择批注位置。"; return }
        let text = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !commentAnchors.isEmpty else { return }
        let records = commentAnchors.map { anchor in
            var record = anchor
            record.pdfBlobId = document.pdfBlobId
            record.text = text
            return record
        }
        insertMarks(records, in: document)
    }
    private func insertMarks(_ records: [PDFTextAnnotation], in document: LibraryDocument) {
        let base = annotations
        let additions = PDFMarkEdit.additions(records, to: base, blob: document.pdfBlobId)
        if additions.insert.isEmpty {
            if let id = additions.existing { markPicker.select([id]) }
            return
        }
        if model.savePDFAnnotations(document: document, store: store, base: base, proposed: base + additions.insert) {
            removal = nil
            handle.view?.clearSelection()
            hint = records.first?.type == "highlight" ? "已保存高亮" : "已保存批注"
        }
    }
    private func removeMark(_ id: String) {
        guard sourceIsCurrent, let document, let pdfDoc, let source = readingState.source,
              markPicker.pick?.document == ObjectIdentifier(pdfDoc), markPicker.pick?.id == id else { return }
        let base = annotations
        let removed = PDFMarkEdit.selected(id, in: base, blob: document.pdfBlobId)
        guard !removed.isEmpty else { markPicker.dismiss(); return }
        let ids = Set(removed.map(\.id))
        if model.savePDFAnnotations(document: document, store: store, base: base, proposed: base.filter { !ids.contains($0.id) }) {
            markPicker.dismiss()
            hint = ""
            removal = RemovedMark(source: source.instanceID, records: removed)
        }
    }
    private func restoreMark(_ undo: RemovedMark) {
        guard removal?.id == undo.id, sourceIsCurrent, let document, readingState.source?.instanceID == undo.source else { return }
        let base = annotations
        let ids = Set(base.map(\.id))
        let missing = undo.records.filter { !ids.contains($0.id) }
        if missing.isEmpty || model.savePDFAnnotations(document: document, store: store, base: base, proposed: base + missing) {
            removal = nil
            hint = "已保存，批注已恢复"
        }
    }
    func findText() {
        guard let pdfDoc,!searchText.isEmpty else { return }
        guard originalTextIndex != nil else { pendingSearch=true;hint="正在准备文字，完成后会自动查找。";return }
        handle.view?.clearSelection()
        searchMatches=originalTextIndex?.selections(in:pdfDoc,query:searchText) ?? [];matchIndex=0
        if searchMatches.isEmpty { hint="没有找到匹配文字。扫描页没有可检索文字层。" }
        else { hint="";showMatch() }
    }
    func showMatch() {
        guard searchMatches.indices.contains(matchIndex) else { return }
        let selection=searchMatches[matchIndex];selection.color = .systemYellow
        handle.view?.setCurrentSelection(selection,animate:true);handle.view?.scrollSelectionToVisible(nil)
        if let page=selection.pages.first,let pdfDoc {
            let index=pdfDoc.index(for:page)
            if index>=0,index<pdfDoc.pageCount { pageChanged(pdfDoc,index) }
        }
    }
    func beginExcerpt() {
        guard originalTextIndex != nil else { hint="正在准备文字，请稍后摘录。";return }
        guard selectedPagesHaveOriginalText else { hint="当前选区没有原文件文字层，可以通过资料详情手动记录摘录与思考。";return }
        excerptQuote=handle.view?.currentSelection?.string?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        guard !excerptQuote.isEmpty else { hint="请先选中一段原文，再摘录到笔记。";return }
        guard sourceIsCurrent else { hint="原文件已变化，请重新选择原文。";return }
        excerptPage=handle.view?.currentSelection?.pages.first.flatMap { pdfDoc?.index(for:$0) } ?? (pageNumber-1)
        excerptFileHash=fileHash
        excerptComment="";targetNoteID="";excerptOperationID=UUID().uuidString.lowercased();excerptPresented=true
    }
    private var selectedPagesHaveOriginalText: Bool {
        guard let pdfDoc,let selection=handle.view?.currentSelection else { return false }
        return originalTextIndex?.contains(selection,in:pdfDoc) == true
    }
    func saveExcerpt() {
        guard excerptPresented else { return }
        do {
            let note:LibraryDocument
            if targetNoteID.isEmpty {
                note=try store.createCatalogNote(sourceID:documentId,quote:excerptQuote,comment:excerptComment,pageIndex:excerptPage,fileHash:excerptFileHash,insideBook:true,noteID:excerptOperationID)
            } else {
                note=try store.appendCatalogExcerpt(noteID:targetNoteID,sourceID:documentId,quote:excerptQuote,comment:excerptComment,pageIndex:excerptPage,fileHash:excerptFileHash,excerptID:excerptOperationID)
            }
            excerptPresented=false;model.catalogChanged();model.openDocument(note)
        } catch { model.reportLocal("保存摘录",error:error) }
    }
}

struct PDFAnnotationsView: View {
    let annotations:[PDFTextAnnotation]
    let currentPDFBlobId:String?
    var onSelect:(PDFTextAnnotation)->Void
    var onChange:([PDFTextAnnotation],[PDFTextAnnotation])->Bool
    @State private var editing:PDFTextAnnotation?
    @State private var editBase:[PDFTextAnnotation]=[]
    @State private var text=""
    @State private var errorMessage:String?
    var body: some View {
        ScrollView {
          LazyVStack(alignment:.leading,spacing:16) {
            ForEach(annotations,id:\.id) { item in
                VStack(alignment:.leading,spacing:8) {
                    HStack {
                        Text(item.type == "highlight" ? "高亮" : "备注").font(.headline)
                        Spacer()
                        if item.needsPlacementReview(for:currentPDFBlobId) {
                            Text("待核对 · 原第 \(item.pageIndex+1) 页").foregroundStyle(.orange)
                        } else {
                            Button("第 \(item.pageIndex+1) 页") { onSelect(item) }
                                .accessibilityIdentifier("pdf-annotation-\(item.id)-page")
                                .accessibilityLabel("前往\(annotationContext(item))")
                        }
                    }
                    if item.needsPlacementReview(for:currentPDFBlobId) {
                        Text("文字已保留。请在当前原文中重新选择位置并添加批注，核对后可删除这条旧记录；导出不使用旧坐标。")
                            .font(.caption).foregroundStyle(LibraryPalette.muted)
                    }
                    if !item.text.isEmpty { Text(item.text).textSelection(.enabled) }
                    HStack {
                        Button("编辑文字") { text=item.text;editBase=annotations;editing=item }
                            .accessibilityIdentifier("pdf-annotation-\(item.id)-edit")
                            .accessibilityLabel("编辑\(annotationContext(item))的文字")
                        Menu("颜色") {
                            ForEach(["#FFE08A","#BDE8C4","#A9D4FF","#FFC8D3"],id:\.self) { color in
                                Button(colorName(color)) { var value=item;value.color=color;_ = save(value,base:annotations) }
                                    .accessibilityIdentifier("pdf-annotation-\(item.id)-color-\(color.dropFirst())")
                                    .accessibilityLabel("将\(annotationContext(item))设为\(colorName(color))")
                            }
                        }
                        .accessibilityIdentifier("pdf-annotation-\(item.id)-color")
                        .accessibilityLabel("修改\(annotationContext(item))的颜色")
                        Spacer()
                        Button("删除",role:.destructive) {
                            if !onChange(annotations,annotations.filter { $0.id != item.id }) { errorMessage="未能保存删除操作，请查看资料库的错误提示后重试。" }
                        }
                        .accessibilityIdentifier("pdf-annotation-\(item.id)-delete")
                        .accessibilityLabel("删除\(annotationContext(item))")
                    }.font(.caption)
                }.padding(12).background(.quaternary,in:RoundedRectangle(cornerRadius:8)).buttonStyle(.borderless)
                    .accessibilityElement(children:.contain)
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
          }.padding()
        }
        .overlay { if annotations.isEmpty { InkUnavailable(title: "暂无本库新增批注", symbol: "pencil.tip", message: "原件自带批注仍保留在 PDF 中；这里管理在本库新增的高亮和备注。") { EmptyView() } } }
        .navigationTitle("高亮与文字批注")
        .sheet(isPresented:Binding(get:{editing != nil},set:{if !$0 { editing=nil }})) {
            NavigationStack {
                Form {
                    TextEditor(text:$text).frame(minHeight:160).accessibilityLabel("批注文字")
                    if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                }.navigationTitle("编辑批注")
                .toolbar {
                    Button("取消") { editing=nil }
                    Button("保存") {
                        if var value=editing { value.text=text;if save(value,base:editBase) { editing=nil } }
                    }
                }
            }.frame(minWidth:320,minHeight:300)
        }
    }
    @discardableResult func save(_ value:PDFTextAnnotation,base:[PDFTextAnnotation])->Bool {
        let saved=onChange(base,base.map { $0.id == value.id ? value : $0 })
        errorMessage=saved ? nil : "批注未能写入当前文件。文字仍保留，请查看资料库的错误提示；版本变化时也会保留恢复草稿。"
        return saved
    }
    func colorName(_ color:String)->String { ["#FFE08A":"黄色","#BDE8C4":"绿色","#A9D4FF":"蓝色","#FFC8D3":"粉色"][color] ?? color }
    func annotationContext(_ annotation:PDFTextAnnotation)->String {
        let page=annotation.needsPlacementReview(for:currentPDFBlobId) ? "待核对，原第" : "第"
        let kind=annotation.type == "highlight" ? "高亮" : "备注"
        let summary=String(annotation.text.split(whereSeparator:{$0.isWhitespace}).joined(separator:" ").prefix(36))
        return "\(page) \(annotation.pageIndex+1) 页\(kind)" + (summary.isEmpty ? "" : "，\(summary)")
    }
}

struct TrashView: View {
    @ObservedObject var model: AppModel
    @State private var purgeTarget: LibraryDocument?
    @State private var purgeTargetDescendantCount = 0
    @State private var emptyTrashIDs: [String]?

    var trashedDocuments: [LibraryDocument] { model.documents.filter { $0.state == "trashed" } }

    private func iconName(for doc: LibraryDocument) -> String {
        switch doc.kind {
        case .folder: return "folder"
        case .pdf, .epub: return "book.closed"
        case .md: return "doc.text"
        }
    }

    var body: some View {
        let descendantCounts = model.trashBatchDescendantCounts()
        Group {
            if trashedDocuments.isEmpty {
                InkUnavailable(title: "回收站为空", symbol: "trash", message: "删除的资料会在这里保留 \(DocumentStore.defaultTrashRetentionDays) 天，可在到期前还原或永久删除。") { EmptyView() }
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:16) {
                        if let error = model.trashError {
                            HStack(alignment: .top, spacing: 10) {
                                Text(error)
                                    .font(.callout)
                                    .foregroundStyle(.red)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button("关闭") { model.trashError = nil }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                            }
                            .padding(12)
                            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        }
                        HStack(spacing: 8) {
                            Text("删除的资料保留 \(DocumentStore.defaultTrashRetentionDays) 天，到期后自动永久清除，也可提前永久删除。还原到原目录；原目录不可用时回到资料库根目录，同名资料会添加数字后缀。")
                                .font(.callout).foregroundStyle(LibraryPalette.muted)
                            if model.purgingTrash {
                                ProgressView().controlSize(.small)
                            }
                        }
                        ForEach(trashedDocuments,id:\.id) { doc in
                            let expired = doc.purgeAt.map { $0 <= Date() } ?? false
                            let nested = descendantCounts[doc.id] ?? 0
                            HStack(spacing: 12) {
                                Image(systemName: iconName(for: doc))
                                    .foregroundStyle(LibraryPalette.muted)
                                VStack(alignment:.leading,spacing:4) {
                                    Text(doc.name)
                                    HStack(spacing: 6) {
                                        if let deadline = doc.purgeAt {
                                            Text(expired ? "已到期，等待清理" : "保留至 \(deadline.formatted(date:.abbreviated,time:.shortened))")
                                        }
                                        if nested > 0 {
                                            Text("· 含 \(nested) 项")
                                        }
                                    }
                                    .font(.caption).foregroundStyle(LibraryPalette.muted)
                                }
                                Spacer()
                                Button("还原") { model.restore(doc) }
                                    .buttonStyle(.bordered).disabled(expired || model.purgingTrash)
                                    .accessibilityLabel("还原 \(doc.name)")
                                Button("永久删除", role: .destructive) {
                                    purgeTargetDescendantCount = nested
                                    purgeTarget = doc
                                }
                                .buttonStyle(.bordered).disabled(model.purgingTrash)
                                .accessibilityLabel("永久删除 \(doc.name)")
                            }.accessibilityElement(children:.contain)
                            Divider()
                        }
                    }.padding()
                }
            }
        }
        .navigationTitle("回收站")
        .toolbar {
            if !trashedDocuments.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button("清空回收站…", role: .destructive) {
                        emptyTrashIDs = trashedDocuments.map(\.id)
                    }
                    .disabled(model.purgingTrash)
                }
            }
        }
        .alert(
            "永久删除？",
            isPresented: Binding(get: { purgeTarget != nil }, set: { if !$0 { purgeTarget = nil } }),
            presenting: purgeTarget
        ) { doc in
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) {
                let id = doc.id
                Task { await model.permanentlyDeleteTrash(ids: [id]) }
            }
        } message: { doc in
            if doc.kind == .folder && purgeTargetDescendantCount > 0 {
                Text("「\(doc.name)」及其内 \(purgeTargetDescendantCount) 项将被永久删除，此操作不可撤销，且会从所有设备与云端彻底移除。")
            } else {
                Text("「\(doc.name)」将被永久删除，此操作不可撤销，且会从所有设备与云端彻底移除。")
            }
        }
        .alert(
            "清空回收站？",
            isPresented: Binding(get: { emptyTrashIDs != nil }, set: { if !$0 { emptyTrashIDs = nil } }),
            presenting: emptyTrashIDs
        ) { ids in
            Button("取消", role: .cancel) {}
            Button("清空回收站", role: .destructive) {
                Task { await model.permanentlyDeleteTrash(ids: ids) }
            }
        } message: { ids in
            Text("回收站中的 \(ids.count) 项内容将被永久删除，此操作不可撤销，且会从所有设备与云端彻底移除。")
        }
    }
}

enum AppRelease {
    static var display: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "未知"
        let build = info?["CFBundleVersion"] as? String ?? ""
        if build.isEmpty || build == version { return version }
        return "\(version)（\(build)）"
    }
}

struct SettingsSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var acquisition: ExternalAcquisitionStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            #if os(macOS)
            VStack(spacing: 0) {
                HStack {
                    Text("设置").font(.title2.bold()).foregroundStyle(LibraryPalette.ink)
                    Spacer()
                    Button("完成") { dismiss() }
                        .buttonStyle(InkButtonStyle(prominent: true)).keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 20).frame(height: 56)
                Divider()
                settingsContent
            }
            .background(LibraryPalette.paper)
            #else
            settingsContent
                .navigationTitle("设置")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 490, idealWidth: 560, minHeight: 460, idealHeight: 620)
        #endif
    }

    private var settingsContent: some View {
        ScrollView {
            VStack(spacing: 18) {
                account
                group("资料库") {
                    link("同步与存储", "arrow.triangle.2.circlepath", detail: storageMode) {
                        StorageSettings(model: model) { dismiss() }
                    }
                    separator
                    link("外置书源", "building.columns") {
                        ExternalSourcesManageView(model: model, acquisition: acquisition)
                    }
                    separator
                    link("找人", "person.2", detail: "设备与备份") { PersonalSettings() }
                    separator
                    link("冲突与恢复草稿", "arrow.triangle.branch") { ConflictResolutionView(model: model) }
                    separator
                    link("回收站", "trash") { TrashView(model: model) }
                }
                group("外观") {
                    appearance
                    separator
                    HStack(spacing: 10) {
                        label("书架主题", "books.vertical")
                        Spacer()
                        ShelfScenePicker().pickerStyle(.menu).labelsHidden().fixedSize()
                    }.padding(.horizontal, 16).frame(minHeight: 48)
                }
                Text("TokenLibrary  ·  \(AppRelease.display)")
                    .font(.caption.monospacedDigit()).foregroundStyle(LibraryPalette.muted)
            }
            .frame(maxWidth: 600)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background(LibraryPalette.paper)
    }

    private var storageMode: String {
        if model.isLocalWorkspace { return "仅本机" }
        if model.session == nil { return "离线" }
        return model.usesOnDemandMedia ? "按需下载" : "完整同步"
    }

    private var account: some View {
        HStack(spacing: 13) {
            Image(systemName: model.session == nil ? "person" : "person.fill")
                .font(.title2).foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(LibraryPalette.evergreen.gradient, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(model.session == nil ? "未登录" : model.username)
                    .font(.headline).foregroundStyle(LibraryPalette.ink).lineLimit(1)
                Text(model.isLocalWorkspace ? "正在使用本机资料库" : model.syncStatusLine)
                    .font(.callout).foregroundStyle(LibraryPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if model.session != nil {
                Button("退出登录") { dismiss(); model.logout() }.buttonStyle(InkButtonStyle())
            } else {
                Button("登录并同步") { dismiss(); model.showConnection() }.buttonStyle(InkButtonStyle(prominent: true))
            }
        }
        .padding(16)
        .background(LinearGradient(colors: [LibraryPalette.selected, LibraryPalette.panel],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var appearance: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                label("显示模式", "circle.lefthalf.filled").fixedSize()
                Spacer()
                modePicker.fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                label("显示模式", "circle.lefthalf.filled")
                modePicker
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 48)
    }

    private var modePicker: some View {
        Picker("显示模式", selection: Binding(get: { model.appearance }, set: model.setAppearance)) {
            ForEach(AppearanceStyle.allCases, id: \.self) { style in Text(style.rawValue).tag(style) }
        }.pickerStyle(.segmented).labelsHidden()
    }

    private var separator: some View {
        Divider().padding(.leading, 50)
    }

    private func label(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.body.weight(.medium))
                .foregroundStyle(LibraryPalette.pine).frame(width: 22).accessibilityHidden(true)
            Text(title).font(.body.weight(.medium)).foregroundStyle(LibraryPalette.ink)
        }
    }

    private func link<Destination: View>(_ title: String, _ symbol: String, detail: String = "",
                                         @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination) {
            HStack(spacing: 8) {
                label(title, symbol)
                Spacer(minLength: 0)
                if !detail.isEmpty { Text(detail).font(.callout) }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).accessibilityHidden(true)
            }
            .foregroundStyle(LibraryPalette.muted)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Rectangle()).shelfHighlight()
        }
        .buttonStyle(.plain)
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(LibraryPalette.muted)
                .padding(.leading, 6).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { content() }
                .background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .strokeBorder(LibraryPalette.muted.opacity(0.14))
                        .allowsHitTesting(false)
                }
        }
    }
}

private struct StorageSettings: View {
    @ObservedObject var model: AppModel
    let closeSettings: () -> Void

    var body: some View {
        Form {
            Section("连接与同步") {
                LabeledContent("服务器") {
                    Text(model.server.isEmpty ? "尚未配置" : model.server).textSelection(.enabled)
                }
                LabeledContent("待提交", value: "\(model.pendingCount) 项")
                if model.session != nil && !model.isLocalWorkspace {
                    Button(model.syncing ? "正在同步…" : "现在同步一次") { model.requestSync() }
                        .disabled(model.syncing)
                }
                Text("资料先保存到本机，联网时自动同步。连接失败时可继续编辑。")
                    .font(.callout).foregroundStyle(LibraryPalette.muted)
            }
            if !model.isLocalWorkspace && model.session != nil {
                Section("文件存储") {
                    Text(model.usesOnDemandMedia ? "按需下载" : "完整同步").font(.headline)
                    Text(model.usesOnDemandMedia
                         ? "原件保存在服务器。打开或手动下载后可离线阅读。全文检索覆盖本机已索引的内容。"
                         : "原件保存在服务器。这台设备也会下载文件，方便离线阅读和全文检索。")
                    Text("本机同步副本不计入服务器备份。").font(.callout).foregroundStyle(LibraryPalette.muted)
                }
                Section("这台设备上的资料") {
                    Text("复制后保留本机原件。再次复制会产生重复的资料。")
                        .font(.callout).foregroundStyle(LibraryPalette.muted)
                    Button("复制到已同步的资料库") { model.copyLocalDocumentsToConnectedLibrary() }
                        .disabled(model.syncing)
                }
            }
            if model.session != nil {
                Section("切换资料库") {
                    if model.isLocalWorkspace {
                        Button("打开已同步的资料库") { closeSettings(); model.showConnectedLibrary() }
                    } else {
                        Button("只看这台设备") { closeSettings(); model.showLocalLibrary() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("同步与存储")
    }
}

#if canImport(UIKit)
private final class PDFLayoutView:PDFView {
    var onLayout:(()->Void)?
    override func layoutSubviews() { super.layoutSubviews();onLayout?() }
    override func didMoveToWindow() { super.didMoveToWindow();setNeedsLayout();onLayout?() }
}
#endif

struct PDFKitView: ViewRepresentable {
    @Binding var pdfDoc: PDFDocument?
    var handle: PDFViewHandle
    var initialPage:Int = 0
    var onPageChange: (PDFDocument,Int) -> Void = { _,_ in }
    var onInstalled: (PDFDocument) -> Void = { _ in }
    var markPicker: PDFMarkPicker?
    #if os(macOS)
    var actions: PDFReaderActions?
    #endif
    func makeCoordinator() -> Coordinator { Coordinator(handle:handle,onPageChange:onPageChange) }
    #if canImport(UIKit)
    func makeUIView(context: Context) -> PDFView { make(context) }
    func updateUIView(_ uiView: PDFView, context: Context) { apply(uiView,context) }
    #else
    func makeNSView(context: Context) -> PDFView { make(context) }
    func updateNSView(_ nsView: PDFView, context: Context) { apply(nsView,context) }
    #endif
    func make(_ context:Context) -> PDFView {
        let view=PDFLayoutView()
        markPicker?.attach(to: view)
        view.onLayout={ [weak coordinator=context.coordinator,weak view] in
            guard let view else { return };coordinator?.layoutReady(view)
        }
        view.autoScales=false
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysAsBook = false
        view.displaysPageBreaks = true
        #if canImport(UIKit)
        view.pageBreakMargins = UIEdgeInsets(top: 5, left: 2, bottom: 5, right: 2)
        view.backgroundColor = UIColor(LibraryPalette.panel)
        #else
        view.markPicker = markPicker
        view.pageBreakMargins = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        view.backgroundColor = NSColor(LibraryPalette.panel)
        #endif
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.scaled(_:)), name: .PDFViewScaleChanged, object: view)
        handle.view=view
        NotificationCenter.default.addObserver(context.coordinator,selector:#selector(Coordinator.changed(_:)),name:.PDFViewPageChanged,object:view)
        apply(view,context);return view
    }
    func apply(_ view:PDFView,_ context:Context) {
        handle.view=view;context.coordinator.onPageChange=onPageChange
        #if os(macOS)
        (view as? PDFLayoutView)?.readerActions = actions
        #endif
        if context.coordinator.requestedDocument !== pdfDoc {
            context.coordinator.installing=true
            let installationID=UUID();context.coordinator.installationID=installationID
            let coordinator=context.coordinator
            coordinator.requestedDocument=pdfDoc
            coordinator.pendingDocument=pdfDoc
            coordinator.pendingCompletion=pdfDoc == nil ? nil : onInstalled
            coordinator.navigation=pdfDoc.map { PDFInitialLayoutNavigation(targetPage:min(max(0,initialPage),max(0,$0.pageCount-1))) }
            coordinator.navigationScheduled=false
            // PDFKit installs a first responder when it adds its scroll view.
            // Doing this inside updateUIView can re-enter SwiftUI's focus graph.
            DispatchQueue.main.async { [weak view, weak coordinator] in
                guard let view, let coordinator, coordinator.installationID == installationID else { return }
                view.document = coordinator.requestedDocument
                if view.document == nil { coordinator.installing=false }
                else { coordinator.layoutReady(view) }
            }
        }
    }
    @MainActor final class Coordinator:NSObject {
        var onPageChange:(PDFDocument,Int)->Void
        var installing=false
        var installationID=UUID()
        let handle: PDFViewHandle
        weak var requestedDocument: PDFDocument?
        var pendingDocument:PDFDocument?
        var pendingCompletion:((PDFDocument)->Void)?
        var navigation:PDFInitialLayoutNavigation?
        var navigationScheduled=false

        func layoutReady(_ view:PDFView) {
            guard installing else { handle.resized(view);return }
            guard !navigationScheduled,let document=pendingDocument,view.document === document,
                  let target=navigation?.targetPage,
                  PDFInitialLayoutNavigation.isReady(size:view.bounds.size,attached:view.window != nil) else { return }
            navigationScheduled=true
            let generation=installationID
            DispatchQueue.main.async { [weak self,weak view] in
                guard let self,let view,self.installationID == generation,self.installing,view.document === document else { return }
                guard PDFInitialLayoutNavigation.isReady(size:view.bounds.size,attached:view.window != nil) else {
                    self.navigationScheduled=false;return
                }
                #if canImport(UIKit)
                view.layoutIfNeeded()
                #else
                view.layoutSubtreeIfNeeded()
                #endif
                if let page=document.page(at:target) { self.handle.install(page: page) }
                self.confirmLayout(view,document:document,generation:generation)
            }
        }
        private func confirmLayout(_ view:PDFView,document:PDFDocument,generation:UUID) {
            DispatchQueue.main.async { [weak self,weak view] in
                guard let self,let view,self.installationID == generation,self.installing,view.document === document else { return }
                var actual=view.currentPage.map { document.index(for:$0) }
                // In a spread PDFKit reports the left page. At low zoom there
                // can also be several complete pages in a continuous viewport.
                if let target = self.navigation?.targetPage, let page = document.page(at: target),
                   view.visiblePages.contains(page) { actual = target }
                if self.navigation?.observe(page:actual,size:view.bounds.size,attached:view.window != nil) == true {
                    self.navigationScheduled=false;self.installing=false
                    self.pendingDocument=nil;self.navigation=nil
                    let completion=self.pendingCompletion;self.pendingCompletion=nil
                    completion?(document)
                } else if actual == self.navigation?.targetPage,
                          PDFInitialLayoutNavigation.isReady(size:view.bounds.size,attached:view.window != nil) {
                    self.confirmLayout(view,document:document,generation:generation)
                } else {
                    // Let the next real layout retry; do not spin on a detached
                    // or zero-size view or publish its temporary first page.
                    self.navigationScheduled=false
                    #if canImport(UIKit)
                    view.setNeedsLayout()
                    #else
                    view.needsLayout = true
                    #endif
                }
            }
        }
        init(handle: PDFViewHandle, onPageChange:@escaping (PDFDocument,Int)->Void) {
            self.handle=handle
            self.onPageChange=onPageChange
        }
        @objc func scaled(_ notification: Notification) {
            guard !installing,!handle.adjusting,let view=notification.object as? PDFView else { return }
            let generation=installationID
            DispatchQueue.main.async { [weak self,weak view] in
                guard let self,let view,!self.installing,self.installationID == generation else { return }
                self.handle.nativeScaleChanged(view)
            }
        }
        @objc func changed(_ notification:Notification) {
            guard !installing,!handle.adjusting,let view=notification.object as? PDFView,let doc=view.document else { return }
            let installationID=self.installationID,callback=onPageChange
            DispatchQueue.main.async {
                guard !self.installing,self.installationID == installationID,view.document === doc,
                      let page = self.handle.readingPage(in: view) else { return }
                self.handle.refitPage()
                callback(doc,doc.index(for:page))
            }
        }
        deinit { NotificationCenter.default.removeObserver(self) }
    }
}
