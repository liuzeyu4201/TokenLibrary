import Foundation
import SwiftUI
import UniformTypeIdentifiers
import Security
import LocalAuthentication
import LibraryCore

protocol PersonalKeyStorage {
    func read() throws -> PersonalKeys?
    func save(_ keys: PersonalKeys, replacing: Bool) throws
    func remove(space: UUID)
}

/// Keychain items are scoped by workspace. No user-supplied device identifier
/// or family password alone is sufficient to obtain the private decryption key.
private struct PersonalKeychain: PersonalKeyStorage {
    let account: String
    var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "TokenLibrary.private.v1",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }
    func read() throws -> PersonalKeys? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw PersonalError.locked }
        return try JSONDecoder().decode(PersonalKeys.self, from: data)
    }
    func save(_ keys: PersonalKeys, replacing: Bool) throws {
        let data = try JSONEncoder().encode(keys)
        if replacing {
            guard try read()?.space == keys.space,
                  SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess else { throw PersonalError.locked }
        } else {
            var values = query
            values[kSecValueData as String] = data
            values[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(values as CFDictionary, nil) == errSecSuccess else { throw PersonalError.locked }
        }
    }
    func remove(space: UUID) {
        guard (try? read()?.space) == space else { return }
        SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class PeopleController: ObservableObject {
    @Published private(set) var library = PersonalLibrary()
    @Published private(set) var workspaceID = UUID()
    @Published private(set) var authorized = false
    @Published private(set) var unlocked = false
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    @Published private(set) var devices: [UUID] = []
    @Published private(set) var drafts: [PersonalItem] = []
    @Published private(set) var receipts: [PersonalReceipt] = []
    @Published private(set) var archive: PersonalArchive?
    @Published var message: String?
    @Published var invitation: String?
    @Published var selected: UUID?
    @Published var presentingCapture = false
    @Published var allowExternal = false
    private var journal: PersonalJournal?
    private var keys: PersonalKeys?
    private var scope = ""
    private var directory: URL?
    private weak var client: SyncClient?
    private var local = true
    private var generation = UUID()
    private var worker: Task<Void, Never>?
    private var rerun = false
    private let preferences: UserDefaults
    private let storage: (String) -> any PersonalKeyStorage
    private var keychain: any PersonalKeyStorage { storage(scope) }
    private var lockKey: String { "people.locked." + scope }
    var manuallyLocked: Bool { preferences.bool(forKey: lockKey) }
    var device: UUID? { client.flatMap { UUID(uuidString: $0.deviceId) } }
    var connected: Bool { !local && client?.baseURL.scheme == "https" }
    var canErase: Bool { keys != nil && (local || (connected && keys?.registration == nil && !devices.isEmpty)) }

    init(preferences: UserDefaults = .standard,
         storage: @escaping (String) -> any PersonalKeyStorage = { PersonalKeychain(account: $0) }) {
        self.preferences = preferences
        self.storage = storage
    }

    func configure(root: URL, client: SyncClient?, local: Bool) {
        let home = NSHomeDirectory() + "/"
        let path = root.standardizedFileURL.path
        let stable = path.hasPrefix(home) ? String(path.dropFirst(home.count)) : path
        let account = BlobIntegrity.sha256(Data(stable.utf8))
        let connection = local ? nil : client
        if account == scope, self.client === connection, self.local == local { return }
        lock()
        scope = account; self.client = connection; self.local = local
        directory = root.appendingPathComponent("Private", isDirectory: true)
        authorized = preferences.bool(forKey: "people.device." + scope)
        workspaceID = UUID()
    }
    func lockManually() {
        guard authorized else { return }
        preferences.set(true, forKey: lockKey)
        lock()
    }
    func lock() {
        generation = UUID()
        worker?.cancel(); worker = nil; rerun = false; busy = false
        invitation = nil; selected = nil; presentingCapture = false; message = nil
        library = PersonalLibrary(); journal = nil; keys = nil
        drafts = []; receipts = []; archive = nil
        unlocked = false; devices = []; status = ""; allowExternal = false
    }
    private func mark(_ enabled: Bool) {
        authorized = enabled
        preferences.set(enabled, forKey: "people.device." + scope)
        preferences.removeObject(forKey: lockKey)
    }
    private func authenticate() async throws {
        let context = LAContext()
        guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "解锁本人设备上的私人资料") else { throw PersonalError.locked }
    }

    func openIfNeeded() async {
        guard !manuallyLocked else { return }
        await unlock()
    }

    func unlock(pairing: String? = nil) async {
        guard !busy, let directory, pairing == nil ? !unlocked : !authorized else { return }
        let run = generation
        message = nil
        busy = true
        defer { if run == generation { busy = false } }
        do {
            if manuallyLocked || pairing != nil { try await authenticate() }
            guard run == generation else { return }
            var identity: PersonalKeys
            if let saved = try keychain.read() {
                identity = saved
            } else if let pairing {
                guard connected else { throw PersonalError.connection }
                identity = try PersonalKeys(pairing: pairing)
                // Persist the credential before a request, so a lost join response is retryable.
                try keychain.save(identity, replacing: false)
                unlocked = false
                mark(true)
            } else {
                // Opening a new device must leave it free to pair with an existing space.
                guard !authorized else { throw PersonalError.device }
                unlocked = true
                return
            }
            if identity.registration == "join" {
                guard let client else { throw PersonalError.connection }
                do { identity = try await client.registerPeople(identity) }
                catch let failure as SyncFailure where ["PERSONAL_DENIED", "PERSONAL_REVOKED"].contains(failure.serverCode) {
                    guard run == generation else { return }
                    keychain.remove(space: identity.space); mark(false)
                    throw PersonalError.invitation
                }
                guard run == generation else { return }
                try keychain.save(identity, replacing: true)
            }
            let store = try PersonalJournal(directory: directory, keys: identity)
            library = try store.snapshot()
            drafts = try store.drafts()
            keys = identity; journal = store; mark(true); unlocked = true
            busy = false
            synchronize()
        } catch { if run == generation { message = error.localizedDescription } }
    }

    // Keep the device pairable if the first edit or backup fails validation.
    private func write<T>(_ operation: (PersonalJournal) throws -> T) throws -> T {
        if let journal { return try operation(journal) }
        guard unlocked, !authorized, let directory else { throw PersonalError.locked }
        let identity = PersonalKeys()
        let store = try PersonalJournal(directory: directory, keys: identity)
        let result = try operation(store)
        do { try keychain.save(identity, replacing: false) }
        catch {
            try? store.eraseLocal()
            throw error
        }
        keys = identity
        journal = store
        mark(true)
        return result
    }

    @discardableResult func save(_ items: [PersonalItem], resolving: Set<UUID> = []) -> Bool {
        guard unlocked, !busy else { return false }
        do {
            library = try write { try $0.commit(items, resolving: resolving) }
            drafts.removeAll { draft in items.contains(where: { $0.id == draft.id }) }
            message = nil
            if !receipts.isEmpty { loadReceipts() }
            synchronize()
            return true
        } catch {
            if let latest = try? journal?.snapshot() { library = latest }
            message = error.localizedDescription
            return false
        }
    }
    func storeDraft(_ item: PersonalItem) {
        guard unlocked, !busy else { return }
        do {
            try write { try $0.draft(item) }
            drafts.removeAll { $0.id == item.id }
            drafts.insert(item, at: 0)
        } catch { message = "无法保存本机草稿。" }
    }
    func discardDraft(_ id: UUID) {
        guard unlocked, let journal else { return }
        do {
            try journal.discardDraft(id)
            drafts.removeAll { $0.id == id }
        } catch { message = "无法清理本机草稿。" }
    }
    func loadReceipts() {
        guard unlocked, let journal else { return }
        do { receipts = try journal.receipts() }
        catch { message = error.localizedDescription }
    }
    func undo(_ receipt: PersonalReceipt) {
        guard unlocked, let journal else { return }
        do {
            library = try journal.undo(receipt)
            message = nil
            loadReceipts()
            synchronize()
        } catch { message = error.localizedDescription }
    }
    func prepareArchive() async {
        guard !busy, unlocked, let journal else { return }
        let run = generation
        busy = true
        defer { if generation == run { busy = false } }
        do {
            try await authenticate()
            guard generation == run else { return }
            archive = try journal.archive()
        } catch { if generation == run { message = error.localizedDescription } }
    }
    func clearArchive() { archive = nil }
    func restore(from url: URL, recovery: String) async {
        guard !busy, unlocked else { return }
        let run = generation
        busy = true
        defer { if generation == run { busy = false } }
        do {
            try await authenticate()
            guard generation == run else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            library = try write { try $0.restore(data: data, recovery: recovery) }
            message = nil
            busy = false
            synchronize()
        } catch { if generation == run { message = "未能恢复。请核对文件和恢复码，恢复仅限全新的私人空间。" } }
    }

    func synchronize() {
        guard let journal, unlocked, !busy else { return }
        guard let client, var identity = keys else {
            status = local ? "仅保存在本机" : "已保存在本机，等待连接"
            return
        }
        guard worker == nil else { rerun = true; return }
        let run = generation
        status = "正在同步私人记录…"
        worker = Task {
            defer { if run == generation { worker = nil } }
            do {
                if identity.registration != nil {
                    identity = try await client.registerPeople(identity)
                    guard run == generation else { return }
                    try keychain.save(identity, replacing: true)
                    keys = identity
                }
                repeat {
                    rerun = false
                    let connected = try await journal.sync(using: client)
                    guard run == generation else { return }
                    devices = connected
                    library = try journal.snapshot()
                    if !receipts.isEmpty { loadReceipts() }
                    status = "已同步至私人空间"
                } while rerun
            } catch let failure as SyncFailure where failure.serverCode == "PERSONAL_REVOKED" {
                guard run == generation else { return }
                try? journal.eraseLocal()
                keychain.remove(space: identity.space)
                lock(); mark(false)
                message = "本设备的私人授权已失效。"
            } catch {
                guard run == generation else { return }
                status = "本机已保存，同步未完成。" + error.localizedDescription
            }
        }
    }

    func invite() async {
        guard let client, let keys, keys.registration == nil, !busy else { return }
        let run = generation
        busy = true
        defer { if run == generation { busy = false } }
        do {
            try await authenticate()
            guard run == generation else { return }
            let code = try await client.invitePeople(keys)
            guard run == generation else { return }
            invitation = code
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(300))
                if self?.invitation == code { self?.invitation = nil }
            }
        } catch { if run == generation { message = error.localizedDescription } }
    }
    func erase() async {
        guard !busy, unlocked, canErase, let journal, let keys else { return }
        let run = generation
        busy = true
        defer { if generation == run { busy = false } }
        do {
            try await authenticate()
            guard generation == run else { return }
            worker?.cancel()
            if !local {
                guard let client else { throw PersonalError.connection }
                try await client.erasePeople(keys)
            }
            guard generation == run else { return }
            try journal.eraseLocal()
            keychain.remove(space: keys.space)
            lock(); mark(false)
            await openIfNeeded()
        } catch { if generation == run { message = "删除未完成，请确认连接后重试。" } }
    }
    func revoke(_ id: UUID) async {
        guard let client, let keys, !busy else { return }
        let run = generation
        busy = true
        defer { if run == generation { busy = false } }
        do {
            try await authenticate()
            guard run == generation else { return }
            try await client.revokePeople(keys, device: id)
            guard run == generation else { return }
            invitation = nil
            busy = false
            synchronize()
        } catch { if run == generation { message = error.localizedDescription } }
    }
}

struct PersonalPrivacy: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        #if os(iOS)
        content.privacySensitive().overlay {
            if phase != .active { LibraryPalette.paper.ignoresSafeArea() }
        }
        #else
        content.privacySensitive()
        #endif
    }
}

/// Open only when a people screen is in use. Returning from background clears
/// transient state, but a deliberate lock always requires an explicit unlock.
struct PeopleAccess: ViewModifier {
    @EnvironmentObject private var people: PeopleController
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content.modifier(PersonalPrivacy())
            .task(id: phase == .active ? people.workspaceID : nil) {
                if phase == .active { await people.openIfNeeded() }
            }
    }
}

struct PersonalSettings: View {
    @EnvironmentObject private var people: PeopleController
    @State private var code = ""
    @State private var removing: UUID?
    @State private var erasing = false
    var body: some View {
        Form {
            if people.unlocked {
                if people.authorized {
                    Section("当前设备") {
                        Text(people.status)
                        if let device = people.device { Text("本机 · " + String(device.uuidString.prefix(8))) }
                        Button("立即锁定") { people.lockManually() }
                    }
                } else if people.connected {
                    Section("加入已有空间") {
                        Text("其他设备已有记录？先在那台设备上选择「授权另一台设备」，再在这里输入配对码。")
                        SecureField("配对码", text: $code)
                        Button("配对") { let input = code; code = ""; Task { await people.unlock(pairing: input) } }.disabled(code.isEmpty || people.busy)
                    }
                } else {
                    Text("找人记录保存在本机。要在设备间同步，请先打开家庭图书馆。")
                }
                if people.authorized && people.connected {
                    Section("授权的设备") {
                        ForEach(people.devices.filter { $0 != people.device }, id: \.self) { id in
                            HStack {
                                Text("设备 · " + String(id.uuidString.prefix(8)))
                                Spacer()
                                Button("撤销授权", role: .destructive) { removing = id }
                            }
                        }
                        Button("同步私人记录") { people.synchronize() }
                        Button("授权另一台设备") { Task { await people.invite() } }.disabled(people.busy || people.devices.isEmpty)
                        if let invitation = people.invitation {
                            Text("请只在本人设备上输入配对码。五分钟内可使用一次。请勿通过聊天服务传送。")
                            Text(invitation).font(.caption.monospaced()).textSelection(.enabled).privacySensitive()
                            Button("隐藏配对码") { people.invitation = nil }
                        }
                    }
                }
                PersonalBackupSection()
                if people.canErase {
                    Section {
                        Button("删除整个私人空间",role:.destructive) { erasing = true }.disabled(people.busy)
                            .alert("删除所有人物和私人记录？", isPresented: $erasing) {
                                Button("取消", role: .cancel) {}
                                Button("验证身份并删除",role: .destructive) { Task { await people.erase() } }
                            } message: {
                                Text("这会清空私人空间和本机草稿，停止其他设备同步，不能从回执撤销。独立备份和离线副本仍可能存在。家庭书库和普通笔记不会改变。")
                            }
                    }
                }
                Section("模型处理") {
                    Text("默认仅在本机整理。私人笔记、联系方式和往来不会进入家庭 AI。")
                    Toggle("允许逐次确认脱敏片段", isOn: $people.allowExternal)
                    if people.allowExternal { Text("仅本次解锁有效。每次发送前还要确认接收方与片段。") }
                }
            } else if !people.busy {
                Button(people.manuallyLocked ? "解锁找人" : "打开找人") { Task { await people.unlock() } }
            }
            if let message = people.message { Text(message).foregroundStyle(.red) }
            if people.busy { ProgressView() }
        }
        .formStyle(.grouped).navigationTitle("找人 · 设备与备份").modifier(PeopleAccess())
        .onDisappear { people.invitation = nil; people.clearArchive(); code = "" }
        .alert("撤销这台设备的授权？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { id in
            Button("取消", role: .cancel) {}
            Button("撤销授权", role: .destructive) { Task { await people.revoke(id) } }
        } message: { _ in Text("停止这台设备的后续同步。设备收到撤销时会清理本机私人记录和草稿，尚未同步的内容会丢失。离线副本无法远程擦除。") }
    }
}

private struct PersonalArchiveFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let bytes: Data
    init(_ bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw PersonalError.invalid }
        bytes = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: bytes) }
}

private struct PersonalBackupSection: View {
    @EnvironmentObject private var people: PeopleController
    @State private var exporting = false
    @State private var importing = false
    @State private var recovery = ""
    var body: some View {
        Section("加密备份") {
            if let backup = people.archive {
                Text("请把这次的恢复码单独存放，丢失后无法找回。")
                Text(backup.recovery).font(.caption.monospaced()).textSelection(.enabled).privacySensitive()
                Button("保存加密文件") { exporting = true }
                Button("隐藏恢复码") { people.clearArchive() }
            } else if people.library.items.isEmpty {
                Text("只能向全新的私人空间恢复，原设备授权和本机草稿不会导入。")
                SecureField("恢复码", text: $recovery)
                Button("选择加密备份并恢复") { importing = true }.disabled(recovery.isEmpty || people.busy)
            } else {
                Text("备份当前人物、私人笔记与往来等记录，不含本机草稿和已删除记录。请先处理设备间的修改冲突。")
                Button("生成加密备份") { Task { await people.prepareArchive() } }
                    .disabled(!people.library.conflicts.isEmpty || people.busy)
            }
        }
        .fileExporter(isPresented: $exporting, document: people.archive.map { PersonalArchiveFile($0.data) },
                      contentType: .data, defaultFilename: "私人空间.tlprivate") { result in
            if case .failure = result { people.message = "未能保存备份。" }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result {
                let key = recovery
                recovery = ""
                Task { await people.restore(from: url, recovery: key) }
            }
        }
    }
}
