import Foundation
import CryptoKit
import GRDB

public enum PersonalError: LocalizedError, Sendable {
    case stale, invalid, locked, invitation, oversized, connection, device
    public var errorDescription: String? {
        switch self {
        case .stale: "另一处已修改此记录。请先核对新内容。"
        case .invalid: "私人记录未通过校验，已保留原内容。"
        case .locked: "请先在本人设备上解锁。"
        case .invitation: "配对码无效或过期，请在已授权设备上重新生成。"
        case .oversized: "本次修改太长，请分次保存。"
        case .connection: "请连接使用 HTTPS 的家庭图书馆。"
        case .device: "本设备的授权无效，请重新配对。"
        }
    }
}

public struct PersonalItem: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case person, note, event, promise, inbox, plan, gathering
    }
    public let id: UUID
    public let kind: Kind
    public var owner: UUID?
    public var title: String
    public var text: String
    public var alias = "", city = "", job = "", circle = "", contact = "", topics = "", focus = "", relationship = ""
    public var introducedBy: UUID?
    public var birthday: Date?
    public var intervalDays = 0
    public var snoozedUntil: Date?
    public var skills: String?
    public var closeness: Int?
    public var phase: String?
    public var role: String?
    public var outcome: String?
    public var priority: Int?
    public var offered: String?
    public var invited: [UUID]?
    public var date: Date
    public var due: Date?
    public var completed: Date?
    public var members: [UUID] = []
    public var deleted = false
    public fileprivate(set) var version: UUID?
    public private(set) var edited: Date
    public init(_ kind: Kind, title: String, text: String = "", owner: UUID? = nil, date: Date = Date(), id: UUID = UUID()) {
        self.kind = kind; self.title = title; self.text = text; self.owner = owner
        self.date = date; self.edited = date; self.id = id
    }
    fileprivate mutating func stamp() { version = UUID(); edited = Date() }
    public var byline: String { [city, job, circle].filter { !$0.isEmpty }.joined(separator: " · ") }
    public var tags: [String] {
        (topics + "、" + (skills ?? "")).components(separatedBy: CharacterSet(charactersIn: "，,、；; \n")).filter { !$0.isEmpty }
    }
}

struct PersonalMutation: Codable, Sendable {
    let data: PersonalItem
    let replaces: [UUID]
}

/// Each mutation replaces only the version a writer saw. Disjoint additions
/// commute. An offline edit of the same version remains visible for review.
public struct PersonalLibrary: Sendable {
    private var heads: [UUID: [PersonalItem]] = [:]
    private var replaced = Set<UUID>()
    public init() {}
    public var conflicts: [[PersonalItem]] {
        heads.values.filter { $0.count > 1 }.sorted { $0[0].id.uuidString < $1[0].id.uuidString }
    }
    /// A child added while another device deleted the parent must not be
    /// silently orphaned. Show only the person until the owner chooses recovery.
    public var recoverablePeople: [PersonalItem] {
        let ids = Set(heads.values.flatMap { $0 }.filter { !$0.deleted }.compactMap(\.owner))
        return ids.compactMap { id in
            guard let versions = heads[id], versions.count == 1, var person = versions.first,
                  person.kind == .person && person.deleted else { return nil }
            person.deleted = false
            return person
        }
    }
    public var items: [PersonalItem] {
        heads.values.compactMap { $0.first }.filter { item in
            !item.deleted && (item.owner.map { heads[$0]?.first?.deleted == false } ?? true)
        }.sorted { $0.edited > $1.edited }
    }
    public subscript(id: UUID) -> PersonalItem? {
        guard let first = heads[id]?.first, !first.deleted, first.owner.map({ heads[$0]?.first?.deleted == false }) ?? true else { return nil }
        return first
    }
    public func children(_ owner: UUID, kind: PersonalItem.Kind) -> [PersonalItem] {
        items.filter { $0.owner == owner && $0.kind == kind }
    }
    public func matching(_ input: String) -> [PersonalItem] {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = ["帮我回忆一下","我要见","下周去","见谁","在哪里","在哪","是做什么的","谁提到过","谁聊过","谁说过","？","?"].reduce(raw) { $0.replacingOccurrences(of: $1, with: "") }
        let all = items
        let promises = raw.contains("答应") && raw.contains("谁")
        let helped = raw.contains("帮过我")
        let records = Dictionary(grouping: all.filter { $0.kind == .event || $0.kind == .promise }, by: \.owner)
        let hits = Set(all.filter { [.event, .promise].contains($0.kind) && ($0.title + $0.text).localizedStandardContains(query) }.compactMap(\.owner))
        return all.filter { p in
            guard p.kind == .person else { return false }
            let own = records[p.id] ?? []
            if promises { return own.contains { $0.kind == .promise && $0.completed == nil } }
            if helped {
                let last = own.compactMap { $0.kind == .event ? $0.date : $0.completed }.max() ?? p.date
                return own.contains { $0.title.contains("帮忙") || $0.text.contains("帮我") || $0.text.contains("帮过我") } &&
                    (!raw.contains("久") || Date().timeIntervalSince(last) >= 90*86_400)
            }
            return (query.isEmpty || hits.contains(p.id) || p.contact == query ||
                [p.title,p.alias,p.text,p.city,p.job,p.circle,p.topics,p.skills ?? "",p.focus,p.relationship].contains { $0.localizedStandardContains(query) })
        }.sorted { a,b in
            let first = [a.title,a.alias].contains(query), second = [b.title,b.alias].contains(query)
            if first != second { return first }
            if a.closeness != b.closeness { return (a.closeness ?? 0) > (b.closeness ?? 0) }
            let order = a.title.localizedStandardCompare(b.title)
            return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
        }
    }
    public func candidates(for input: String) -> [PersonalItem] {
        matching("").filter { p in
            [p.title,p.alias,p.contact].contains { !$0.isEmpty && input.localizedStandardContains($0) }
        }
    }
    public func reminders(now: Date = Date(), calendar: Calendar = .current) -> [(PersonalItem, Date, String)] {
        let all = items
        let start = calendar.startOfDay(for: now)
        let limit = calendar.date(byAdding: .day, value: 8, to: start) ?? now
        var result: [(PersonalItem, Date, String)] = []
        let grouped = Dictionary(grouping: all, by: \.owner)
        for p in all where p.kind == .person {
            let own = grouped[p.id] ?? []
            for task in own where task.kind == .promise && task.completed == nil {
                if let due = task.due, due < limit { result.append((p, due, task.title)) }
            }
            if let until = p.snoozedUntil, until > now { continue }
            if let birthday = p.birthday, let date = calendar.nextDate(after: start.addingTimeInterval(-1), matching: calendar.dateComponents([.month,.day], from: birthday), matchingPolicy: .nextTime), date < limit {
                result.append((p,date,"生日"))
            }
            if p.intervalDays > 0 && own.allSatisfy({ $0.kind != .event && $0.completed == nil }),
               let first = calendar.date(byAdding: .day, value: 7, to: p.date), first < limit, now.timeIntervalSince(p.date) < 30*86_400 {
                result.append((p, first, "初次回访"))
            } else if p.intervalDays > 0 {
                let last = own.compactMap { $0.kind == .event ? $0.date : $0.completed }.max() ?? p.date
                if let due = calendar.date(byAdding: .day, value: p.intervalDays, to: last), due < limit {
                    result.append((p, due, "联系一下"))
                }
            }
        }
        return result.sorted { $0.1 < $1.1 }
    }

    mutating func apply(_ changes: [PersonalMutation]) throws {
        for change in changes {
            let item = change.data
            guard let version = item.version, !change.replaces.contains(version) else { throw PersonalError.invalid }
            replaced.formUnion(change.replaces)
            var versions = heads[item.id] ?? []
            versions.removeAll { $0.version == version || $0.version.map(replaced.contains) == true }
            if !replaced.contains(version) { versions.append(item) }
            heads[item.id] = versions.sorted { ($0.version?.uuidString ?? "") < ($1.version?.uuidString ?? "") }
        }
    }
    func mutations(_ items: [PersonalItem], resolving: Set<UUID> = []) throws -> [PersonalMutation] {
        guard !items.isEmpty, Set(items.map(\.id)).count == items.count else { throw PersonalError.invalid }
        return try items.map { original in
            var item = original
            let versions = heads[item.id] ?? []
            let parents = versions.compactMap(\.version)
            guard versions.allSatisfy({ $0.kind == item.kind && $0.owner == item.owner }),
                  !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PersonalError.invalid }
            if resolving.isEmpty {
                guard parents == (item.version.map { [$0] } ?? []) else { throw PersonalError.stale }
            } else {
                guard items.count == 1, Set(parents) == resolving, parents.count > 1 else { throw PersonalError.stale }
            }
            if [.note,.event,.promise].contains(item.kind) && !item.deleted {
                guard let owner = item.owner, self[owner]?.kind == .person || items.contains(where: { $0.id == owner && $0.kind == .person && !$0.deleted }) else { throw PersonalError.invalid }
            }
            item.stamp()
            return PersonalMutation(data: item, replaces: parents)
        }
    }
}

public struct PersonalKeys: Codable, Sendable, Equatable {
    public let space: UUID
    private(set) var secret: Data
    let credential: Data
    public var registration: String?
    var invitation: Data?
    static func random() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
    public init() {
        space = UUID(); secret = Self.random(); credential = Self.random()
        registration = "create"
    }
    public init(pairing code: String) throws {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard parts.count == 2, let space = UUID(uuidString: String(parts[0])),
              let grant = Data(base64Encoded: String(parts[1])), grant.count == 32 else { throw PersonalError.invitation }
        self.space = space; secret = Data(); credential = Self.random()
        invitation = grant; registration = "join"
    }
    func registered(wrapped: Data?) throws -> Self {
        var result = self
        if let invitation {
            guard let wrapped else { throw PersonalError.invitation }
            result.secret = try AES.GCM.open(AES.GCM.SealedBox(combined: wrapped),
                using: SymmetricKey(data: invitation), authenticating: pairingContext)
        }
        guard result.secret.count == 32 else { throw PersonalError.invitation }
        result.registration = nil; result.invitation = nil
        return result
    }
    private var pairingContext: Data { Data(("TokenLibrary.pair.v1/" + space.uuidString).utf8) }
    static func proof(_ grant: Data) -> Data { Data(SHA256.hash(data: Data("TokenLibrary.join.v1".utf8) + grant)) }
    func wrapped(_ grant: Data) throws -> Data {
        guard secret.count == 32, let result = try AES.GCM.seal(secret, using: SymmetricKey(data: grant), authenticating: pairingContext).combined else { throw PersonalError.invitation }
        return result
    }
    func code(_ grant: Data) -> String {
        [space.uuidString, grant.base64EncodedString()].joined(separator: ".")
    }
    private func context(_ id: UUID) -> Data { Data(("TokenLibrary.people.v1/" + space.uuidString + "/" + id.uuidString).utf8) }
    func seal(_ data: Data, id: UUID) throws -> Data {
        guard secret.count == 32, let sealed = try AES.GCM.seal(data, using: SymmetricKey(data: secret), authenticating: context(id)).combined else { throw PersonalError.invalid }
        return sealed
    }
    func open(_ data: Data, id: UUID) throws -> Data {
        guard secret.count == 32 else { throw PersonalError.invalid }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: SymmetricKey(data: secret), authenticating: context(id))
    }
}

struct PersonalEnvelope: Codable, Sendable, Equatable {
    let id: UUID
    let sealed: Data
}
struct PersonalReply: Decodable, Sendable {
    let devices: [UUID]
    let latest: Int64
    let changes: [PersonalEnvelope]
    var wrapped: Data? = nil
}

final class PersonalNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension SyncClient {
    func people(_ action: String, keys: PersonalKeys, after: Int64 = 0, changes: [PersonalEnvelope] = [],
                invitation: Data? = nil, wrapped: Data? = nil, target: UUID? = nil) async throws -> PersonalReply {
        struct Request: Encodable {
            let action: String, space: UUID, credential: Data, after: Int64
            let changes: [PersonalEnvelope], invitation: Data?, wrapped: Data?, target: UUID?
        }
        guard baseURL.scheme == "https", sessionToken != nil, epoch != nil else { throw PersonalError.connection }
        var req = try request(path: "/api/v1/sync/people", method: "POST", auth: true)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        req.httpBody = try JSONEncoder().encode(Request(action: action, space: keys.space, credential: keys.credential,
            after: after, changes: changes, invitation: invitation.map(PersonalKeys.proof), wrapped: wrapped, target: target))
        let data = try await perform(req, retry: false, delegate: PersonalNoRedirect()).0
        let response = try JSONDecoder().decode(PersonalReply.self, from: data)
        guard action == "erase" ? response.devices.isEmpty : response.devices.contains(where: { $0 == UUID(uuidString: deviceId) }) else { throw PersonalError.device }
        return response
    }
    @discardableResult public func registerPeople(_ keys: PersonalKeys) async throws -> PersonalKeys {
        guard let registration = keys.registration else { return keys }
        let reply = try await people(registration, keys: keys, invitation: keys.invitation)
        return try keys.registered(wrapped: reply.wrapped)
    }
    public func invitePeople(_ keys: PersonalKeys) async throws -> String {
        let grant = PersonalKeys.random()
        _ = try await people("invite", keys: keys, invitation: grant, wrapped: keys.wrapped(grant))
        return keys.code(grant)
    }
    public func erasePeople(_ keys: PersonalKeys) async throws {
        _ = try await people("erase", keys: keys)
    }
    public func revokePeople(_ keys: PersonalKeys, device: UUID) async throws {
        _ = try await people("revoke", keys: keys, target: device)
    }
}

/// The SQLite journal stores authenticated ciphertext only. The family
/// DocumentStore, search index and ordinary sync queue never receive these rows.
public final class PersonalJournal: Sendable {
    private let db: DatabaseQueue
    let keys: PersonalKeys
    public init(directory: URL, keys: PersonalKeys) throws {
        guard keys.secret.count == 32 else { throw PersonalError.locked }
        self.keys = keys
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        db = try DatabaseQueue(path: directory.appendingPathComponent(keys.space.uuidString + ".sqlite").path)
        try db.write { db in
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS drafts(id TEXT PRIMARY KEY,sealed BLOB NOT NULL)")
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS journal(id TEXT PRIMARY KEY,sealed BLOB NOT NULL,seq INTEGER UNIQUE)")
        }
    }
    private func decode(_ item: PersonalEnvelope) throws -> [PersonalMutation] {
        try JSONDecoder().decode([PersonalMutation].self, from: keys.open(item.sealed, id: item.id))
    }
    private func load(_ db: Database) throws -> PersonalLibrary {
        var library = PersonalLibrary()
        let rows = try Row.fetchCursor(db, sql: "SELECT id,sealed FROM journal ORDER BY rowid")
        while let row = try rows.next() {
            guard let id = UUID(uuidString: row["id"]) else { throw PersonalError.invalid }
            try library.apply(decode(PersonalEnvelope(id: id, sealed: row["sealed"])))
        }
        return library
    }
    public func snapshot() throws -> PersonalLibrary { try db.read(load) }
    @discardableResult public func commit(_ items: [PersonalItem], resolving: Set<UUID> = []) throws -> PersonalLibrary {
        try db.write { db in
            var library = try load(db)
            try append(items, to: &library, resolving: resolving, db: db)
            return library
        }
    }
    private func append(_ items: [PersonalItem], to library: inout PersonalLibrary, resolving: Set<UUID> = [], db: Database) throws {
            let changes = try library.mutations(items, resolving: resolving)
            let id = UUID()
            let data = try keys.seal(JSONEncoder().encode(changes), id: id)
            guard data.count <= 512 * 1024 else { throw PersonalError.oversized }
            try db.execute(sql: "INSERT INTO journal(id,sealed) VALUES (?,?)", arguments: [id.uuidString,data])
            try library.apply(changes)
            for item in items {
                try db.execute(sql: "DELETE FROM drafts WHERE id=?", arguments: [item.id.uuidString])
            }
    }
    func outgoing() throws -> (Int64,[PersonalEnvelope]) {
        try db.read { db in
            let cursor = try Int64.fetchOne(db, sql: "SELECT COALESCE(max(seq),0) FROM journal") ?? 0
            var bytes = 0, items: [PersonalEnvelope] = []
            for row in try Row.fetchAll(db, sql: "SELECT id,sealed FROM journal WHERE seq IS NULL ORDER BY rowid LIMIT 16") {
                guard let id = UUID(uuidString: row["id"]) else { throw PersonalError.invalid }
                let envelope = PersonalEnvelope(id: id, sealed: row["sealed"])
                bytes += envelope.sealed.count
                if bytes > 1_024_000 { break }
                items.append(envelope)
            }
            return (cursor,items)
        }
    }
    func accept(_ response: PersonalReply, after: Int64) throws {
        guard response.latest >= after + Int64(response.changes.count),
              !response.changes.isEmpty || response.latest == after else { throw PersonalError.invalid }
        try db.write { db in
            var seq = after
            for item in response.changes {
                seq += 1
                _ = try decode(item)
                if let row = try Row.fetchOne(db, sql: "SELECT seq,sealed FROM journal WHERE id=?", arguments: [item.id.uuidString]) {
                    let position: Int64? = row["seq"]
                    guard (position == nil || position == seq), (row["sealed"] as Data) == item.sealed else { throw PersonalError.invalid }
                    try db.execute(sql: "UPDATE journal SET seq=? WHERE id=?", arguments: [seq,item.id.uuidString])
                } else {
                    try db.execute(sql: "INSERT INTO journal(id,sealed,seq) VALUES (?,?,?)", arguments: [item.id.uuidString,item.sealed,seq])
                }
            }
        }
    }
    public func sync(using client: SyncClient) async throws -> [UUID] {
        while true {
            try Task.checkCancellation()
            let (after,changes) = try outgoing()
            let response = try await client.people("sync", keys: keys, after: after, changes: changes)
            try Task.checkCancellation()
            try accept(response, after: after)
            if after + Int64(response.changes.count) == response.latest, try outgoing().1.isEmpty { return response.devices }
        }
    }
}

public struct PersonalReceipt: Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let entries: [PersonalItem]
    fileprivate let original: [PersonalMutation]
}

public struct PersonalArchive: Sendable {
    public let data: Data
    public let recovery: String
    fileprivate static let context = Data("TokenLibrary.private.snapshot.v1".utf8)
}

extension PersonalJournal {
    /// A draft has no sequence number and is never uploaded, exported or indexed.
    public func draft(_ item: PersonalItem) throws {
        let bytes = try keys.seal(JSONEncoder().encode(item), id: item.id)
        try db.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO drafts(id,sealed) VALUES (?,?)", arguments: [item.id.uuidString, bytes])
        }
    }
    public func eraseLocal() throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM drafts")
            try db.execute(sql: "DELETE FROM journal")
        }
    }
    public func discardDraft(_ id: UUID) throws {
        try db.write { try $0.execute(sql: "DELETE FROM drafts WHERE id=?", arguments: [id.uuidString]) }
    }
    public func drafts() throws -> [PersonalItem] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT id,sealed FROM drafts ORDER BY rowid DESC").map { row in
                guard let id = UUID(uuidString: row["id"]) else { throw PersonalError.invalid }
                return try JSONDecoder().decode(PersonalItem.self, from: keys.open(row["sealed"], id: id))
            }
        }
    }
    public func receipts(now: Date = Date()) throws -> [PersonalReceipt] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT id,sealed FROM journal ORDER BY rowid DESC").compactMap { row in
                guard let id = UUID(uuidString: row["id"]) else { throw PersonalError.invalid }
                let changes = try decode(PersonalEnvelope(id: id, sealed: row["sealed"]))
                guard let date = changes.first?.data.edited, (0...86_400).contains(now.timeIntervalSince(date)),
                      changes.allSatisfy({ $0.replaces.count <= 1 }) else { return nil }
                return PersonalReceipt(id: id, date: date, entries: changes.map(\.data), original: changes)
            }.sorted { $0.date > $1.date }
        }
    }
    public func undo(_ receipt: PersonalReceipt, now: Date = Date()) throws -> PersonalLibrary {
        try db.write { db in
            guard (0...86_400).contains(now.timeIntervalSince(receipt.date)) else { throw PersonalError.stale }
            var library = try load(db)
            var prior: [UUID:PersonalItem] = [:]
            let needed = Set(receipt.original.flatMap(\.replaces))
            let rows = try Row.fetchCursor(db, sql: "SELECT id,sealed FROM journal")
            while prior.count < needed.count, let row = try rows.next() {
                guard let id = UUID(uuidString: row["id"]) else { throw PersonalError.invalid }
                for change in try decode(PersonalEnvelope(id: id, sealed: row["sealed"])) {
                    if let version = change.data.version, needed.contains(version) { prior[version] = change.data }
                }
            }
            guard prior.count == needed.count else { throw PersonalError.stale }
            let changed = Set(receipt.entries.map(\.id))
            let reverse = try receipt.original.map { change -> PersonalItem in
                var item = change.data
                if let version = change.replaces.first, let previous = prior[version] {
                    item = previous
                    item.version = change.data.version
                } else {
                    if item.kind == .person, library.items.contains(where: {
                        !changed.contains($0.id) && ($0.owner == item.id || $0.introducedBy == item.id || $0.members.contains(item.id))
                    }) { throw PersonalError.stale }
                    item.deleted = true
                }
                return item
            }
            // append checks every version again inside this transaction, including tombstones.
            try append(reverse, to: &library, db: db)
            return library
        }
    }
    /// An independent snapshot, without device credentials, drafts, tombstones or the old space key.
    public func archive() throws -> PersonalArchive {
        let library = try snapshot()
        guard library.conflicts.isEmpty, library.recoverablePeople.isEmpty else { throw PersonalError.stale }
        let key = PersonalKeys.random()
        let items = library.items
        guard !items.isEmpty else { throw PersonalError.invalid }
        guard let bytes = try AES.GCM.seal(JSONEncoder().encode(items), using: SymmetricKey(data: key),
            authenticating: PersonalArchive.context).combined else { throw PersonalError.invalid }
        return PersonalArchive(data: bytes, recovery: key.base64EncodedString())
    }
    public func restore(data: Data, recovery: String) throws -> PersonalLibrary {
        guard let key = Data(base64Encoded: recovery.trimmingCharacters(in: .whitespacesAndNewlines)), key.count == 32 else { throw PersonalError.invalid }
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: SymmetricKey(data: key), authenticating: PersonalArchive.context)
        let entries = try JSONDecoder().decode([PersonalItem].self, from: bytes)
        guard !entries.isEmpty else { throw PersonalError.invalid }
        return try db.write { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM journal") == 0 else { throw PersonalError.stale }
            var library = PersonalLibrary()
            for var item in entries.filter({ $0.kind == .person }) + entries.filter({ $0.kind != .person }) {
                item.version = nil
                try append([item], to: &library, db: db)
            }
            return library
        }
    }
}

/// A closed set of topics. Neither free text nor arbitrary tags cross this boundary.
public enum GreetingTopic: String, CaseIterable, Sendable {
    case sound = "声音采集", books = "阅读", outdoors = "户外活动", photo = "摄影", art = "艺术", sport = "运动", food = "美食"
    public static func match(_ person: PersonalItem) -> Self? {
        for tag in person.tags {
            switch tag {
            case "声音采集", "录音", "声音设计", "声音": return .sound
            case "读书", "阅读", "书籍": return .books
            case "摄影", "拍照", "建筑摄影": return .photo
            case "徒步", "露营", "登山": return .outdoors
            case "绘画", "艺术": return .art
            case "网球", "运动", "跑步": return .sport
            case "美食", "烹饪": return .food
            default: continue
            }
        }
        return nil
    }
    public var prompt: String {
        "对方喜欢" + rawValue + "。请写一句轻松的中文问候，不要添加姓名、经历或其他事实。只返回问候语。"
    }
    public func request(enabled: Bool, confirmed: Bool, endpoint: String, model: String, token: String) throws -> URLRequest {
        guard enabled, confirmed, let url = URL(string: endpoint), url.scheme == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !model.isEmpty, model.count <= 128, token.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw PersonalError.invalid }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["model":model, "messages":[["role":"user","content":prompt]]])
        return req
    }
    public func suggestion(enabled: Bool, confirmed: Bool, endpoint: String, model: String, token: String) async throws -> String {
        let req = try request(enabled: enabled, confirmed: confirmed, endpoint: endpoint, model: model, token: token)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: req, delegate: PersonalNoRedirect())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw PersonalError.connection }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65_536 else { throw PersonalError.oversized }
            data.append(byte)
        }
        struct Answer: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String }
                let message: Message
            }
            let choices: [Choice]
        }
        guard let suggestion = try JSONDecoder().decode(Answer.self, from: data).choices.first?.message.content,
              (1...500).contains(suggestion.count) else { throw PersonalError.invalid }
        return suggestion
    }
}

extension PersonalItem {
    public static func gatheringEvent(for owner: UUID, gathering: PersonalItem) -> PersonalItem {
        // The same gathering and attendee use the same record on every device.
        let data = Data(("TokenLibrary.attendance.v1/" + gathering.id.uuidString + "/" + owner.uuidString).utf8)
        let bytes = Array(SHA256.hash(data: data))
        let id = UUID(uuid: (bytes[0],bytes[1],bytes[2],bytes[3],bytes[4],bytes[5],bytes[6],bytes[7],
                             bytes[8],bytes[9],bytes[10],bytes[11],bytes[12],bytes[13],bytes[14],bytes[15]))
        return PersonalItem(.event,title:"聚会",text:gathering.title,owner:owner,date:gathering.date,id:id)
    }
    public static func promise(in text: String, owner: UUID, now: Date = Date(), calendar: Calendar = .current) -> PersonalItem? {
        guard let clause = text.components(separatedBy: CharacterSet(charactersIn: "，。；,;\n")).last(where: { line in
            ["发给","带给","寄给","把","约好","答应","帮他","帮她","提醒我","还给"].contains(where: { line.contains($0) })
        }) else { return nil }
        let weekdays = ["日","一","二","三","四","五","六"]
        let today = calendar.startOfDay(for: now)
        let distance: Int
        if clause.contains("后天") { distance = 2 }
        else if clause.contains("明天") { distance = 1 }
        else if clause.contains("今天") { distance = 0 }
        else if let i = weekdays.firstIndex(where: { clause.contains("周" + $0) || clause.contains("星期" + $0) }) {
            let current = calendar.component(.weekday, from: today) - 1
            distance = clause.contains("下周") ? (i + 6) % 7 - (current + 6) % 7 + 7 : (i - current + 7) % 7
        } else { return nil }
        var task = PersonalItem(.promise, title: clause, owner: owner, date: now)
        task.due = calendar.date(byAdding: .day, value: distance, to: today)
        return task
    }
}

extension PersonalLibrary {
    /// Resolve only explicit introductions. A known introducer cannot become the target of the note.
    public func introduction(_ text: String) -> PersonalItem? {
        guard let parts = text.firstMatch(of: /^(.*?)介绍我认识了?([\u{4e00}-\u{9fff}]{2,4})(?:[，,。 ]|$)/) else { return nil }
        let people = candidates(for: String(parts.1))
        guard people.count == 1 else { return nil }
        var person = PersonalItem(.person,title:String(parts.2),text:text)
        person.introducedBy = people[0].id
        if let location = text.firstMatch(of: /在([\u{4e00}-\u{9fff}]{2,6}?)做([^，。,]+)/) {
            person.city = String(location.1); person.job = String(location.2)
        }
        return person
    }
}

/// Offline lookup only. Do not infer a city from a province or transmit an address.
public struct PersonalCity: Decodable, Sendable {
    public let name: String
    public let lat, lng: Double
    let aliases: [String]
    public static let all: [Self] = {
        guard let url = Bundle.module.url(forResource: "OfflineCities", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }()
    private static let names: [String:Self] = {
        var result = [String:Self](), ambiguous = Set<String>()
        for city in all {
            for alias in city.aliases + [city.name] where !alias.isEmpty {
                let key = alias.lowercased()
                if let existing = result[key], existing.name != city.name { ambiguous.insert(key) }
                result[key] = city
            }
        }
        for key in ambiguous { result.removeValue(forKey:key) }
        return result
    }()
    public static func resolve(_ input: String) -> Self? {
        names[input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }
}
