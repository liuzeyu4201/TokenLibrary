import XCTest
import Foundation
@testable import LibraryCore

final class NotebookPeopleTests: XCTestCase, @unchecked Sendable {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func book(_ name: String, store: DocumentStore) throws -> LibraryDocument {
        try store.createDocument(LibraryDocument(id: UUID().uuidString.lowercased(), kind: .pdf, parentId: "root", name: name, markdown: "", pdfPath: nil, revision: 0, localGeneration: 0, state: "active", purgeAt: nil, status: .pending, annotationsJSON: "[]"))
    }
    func testFamilyAttachmentResolverCannotReachPrivateJournal() throws {
        let base = try root()
        let family = try DocumentStore(directory: base)
        let keys = PersonalKeys()
        let dir = base.appendingPathComponent("Private")
        let privateStore = try PersonalJournal(directory:dir,keys:keys)
        try privateStore.commit([PersonalItem(.person,title:"测试")])
        let name = keys.space.uuidString + ".sqlite"
        XCTAssertThrowsError(try family.resolveAttachment(path: "Private/" + name))
        try FileManager.default.createSymbolicLink(at:base.appendingPathComponent("alias"),withDestinationURL:dir)
        XCTAssertThrowsError(try family.resolveAttachment(path: "alias/" + name))
        for _ in 0..<20 {
            let asset = try family.importAttachment(data:Data("fixture".utf8),fileName:"声音.png",mime:"image/png")
            XCTAssertTrue(try family.resolveAttachment(path:asset.path).path.hasSuffix(".png"))
        }
    }
    func testNestedDirectoriesAndAtomicReparenting() throws {
        let store = try DocumentStore(directory: root())
        let a = try store.createNotebookItem(title: "记录", directory: true, rootID: "root")
        let b = try store.createNotebookItem(title: "沿岸", directory: true, home: .folder(a.id), rootID: "root")
        let c = try store.createNotebookItem(title: "桥下", directory: true, home: .folder(b.id), rootID: "root")
        let note = try store.createNotebookItem(title: "木桥", home: .folder(c.id), rootID: "root")
        let ordinary = try book("test.pdf", store: store)
        let pending = try store.pending().count
        XCTAssertThrowsError(try store.moveDocument(id: ordinary.id, to: a.id))
        XCTAssertThrowsError(try store.moveDocument(id: note.id, to: "root"))
        XCTAssertThrowsError(try store.createCatalogNote(sourceID: ordinary.id, quote: "摘录", parentID: a.id))
        XCTAssertThrowsError(try store.placeNoteItem(id: a.id, in: .folder(c.id)))
        XCTAssertThrowsError(try store.placeNoteItem(id: a.id, in: .folder(a.id)))
        XCTAssertThrowsError(try store.placeNoteItem(id: note.id, in: .book(c.id)))
        XCTAssertThrowsError(try store.createNotebookItem(title: "沿岸", directory: true, home: .folder(a.id), rootID: "root"))
        XCTAssertEqual(try store.pending().count, pending)
        let tree = try NotebookIndex(store.listDocuments())
        XCTAssertEqual(tree.breadcrumb(c.id), "记录 / 沿岸 / 桥下")
        XCTAssertEqual(tree.counts[a.id], 1)
        try store.placeNoteItem(id: c.id, in: .folder(a.id), title: "水声")
        let changed = try NotebookIndex(store.listDocuments())
        XCTAssertEqual(changed.breadcrumb(c.id), "记录 / 水声")
        XCTAssertEqual(changed.homes[note.id], .folder(c.id))
        try store.trash(id: c.id)
        XCTAssertEqual(try NotebookIndex(store.listDocuments()).homes[note.id], .unfiled)
    }
    func testNotePreviewOmitsHeadingAndLinkTargetAndReadsActiveNotesOnly() throws {
        let store = try DocumentStore(directory: root())
        let source = try book("A.pdf", store: store)
        let note = try store.createNotebookItem(title: "回访", home: .book(source.id), rootID: "root")
        XCTAssertNil(try store.notePreview(id: note.id))
        _ = try store.updateMarkdown(id: note.id, markdown: "# 回访\n\n- 去[河边](tokenlibrary://document/test)走走\n\n下一段")
        XCTAssertEqual(try store.notePreview(id: note.id), "去河边走走")
        _ = try store.updateMarkdown(id: note.id, markdown: #"去<span style="color:#3069D6">**河边**</span>走走，记下 `</span>`"#)
        XCTAssertEqual(try store.notePreview(id: note.id), "去河边走走，记下 `</span>`")
        try store.trash(id: note.id)
        XCTAssertNil(try store.notePreview(id: note.id))
    }

    func testTrashAndRestoreOnlyTheSelectedBookNote() throws {
        let store = try DocumentStore(directory: root())
        let source = try book("A.pdf", store: store)
        let first = try store.createCatalogNote(sourceID: source.id, quote: "原文", insideBook: true)
        let other = try store.createNotebookItem(title: "保留", home: .book(source.id), rootID: "root")
        _ = try store.updateMarkdown(id: first.id, markdown: "最后一次编辑")

        try store.trash(id: first.id, ifAttachedTo: source.id)
        let removed = try XCTUnwrap(store.loadDocument(id: first.id))
        XCTAssertEqual(removed.state, "trashed")
        XCTAssertNotNil(removed.purgeAt)
        XCTAssertEqual(try store.loadDocument(id: source.id)?.state, "active")
        XCTAssertEqual(try NotebookIndex(store.listDocuments()).attached[source.id], [other.id])
        XCTAssertThrowsError(try store.trash(id: first.id, ifAttachedTo: source.id))
        XCTAssertEqual(try store.pending().filter { $0.action == "trash" }.map(\.objectId), [first.id])

        try store.trash(id: other.id, ifAttachedTo: source.id)
        XCTAssertNil(try NotebookIndex(store.listDocuments()).attached[source.id])
        try store.restore(id: first.id)
        XCTAssertEqual(try NotebookIndex(store.listDocuments()).attached[source.id], [first.id])
        let restored = try XCTUnwrap(store.loadDocument(id: first.id))
        XCTAssertEqual(restored.markdown, "最后一次编辑")
        XCTAssertEqual(restored.catalog.excerpts.first?.quote, "原文")
    }

    func testStaleBookNoteConfirmationCannotTrashAMovedNoteOrTheBook() throws {
        let store = try DocumentStore(directory: root())
        let source = try book("A.pdf", store: store)
        let note = try store.createNotebookItem(title: "记录", home: .book(source.id), rootID: "root")
        try store.placeNoteItem(id: note.id, in: .unfiled)
        let before = try store.pending()
        XCTAssertThrowsError(try store.trash(id: note.id, ifAttachedTo: source.id))
        XCTAssertThrowsError(try store.trash(id: source.id, ifAttachedTo: source.id))
        XCTAssertEqual(try store.pending(), before)
        XCTAssertEqual(try store.loadDocument(id: note.id)?.state, "active")
        try store.placeNoteItem(id: note.id, in: .book(source.id))
        try store.trash(id: source.id)
        XCTAssertThrowsError(try store.trash(id: note.id, ifAttachedTo: source.id))
        XCTAssertTrue(try NotebookIndex(store.listDocuments()).standalone.contains(note.id))
    }

    func testBookIsACollectionAndExcerptProvenanceIsIndependent() throws {
        let store = try DocumentStore(directory: root())
        let a = try book("A.pdf", store: store), b = try book("B.pdf", store: store)
        let legacy = try store.createCatalogNote(sourceID: a.id, quote: "旧引用")
        let attached = try store.createCatalogNote(sourceID: a.id, quote: "原文", insideBook: true)
        let blank = try store.createNotebookItem(title: "另一篇", home: .book(a.id), rootID: "root")
        let initial = try NotebookIndex(store.listDocuments())
        XCTAssertEqual(initial.standalone, [legacy.id])
        XCTAssertEqual(Set(initial.attached[a.id] ?? []), [attached.id,blank.id])
        _ = try store.updateMarkdown(id: attached.id, markdown: "新正文")
        let moved = try store.placeNoteItem(id: attached.id, in: .book(b.id))
        XCTAssertEqual(moved.markdown,"新正文")
        XCTAssertEqual(moved.catalog.excerpts.first?.sourceID, a.id)
        XCTAssertEqual(moved.catalog.noteHome, .book(b.id))
        XCTAssertThrowsError(try store.placeNoteItem(id: attached.id, in: .unfiled, expectedHome: .book(a.id)))
        try store.trash(id: b.id)
        XCTAssertTrue(try NotebookIndex(store.listDocuments()).standalone.contains(attached.id))
        try store.restore(id: b.id)
        XCTAssertEqual(try NotebookIndex(store.listDocuments()).attached[b.id], [attached.id])
        try store.placeNoteItem(id: attached.id, in: .unfiled)
        XCTAssertEqual(try store.loadDocument(id: attached.id)?.catalog.excerpts.first?.quote, "原文")
    }
    func testAnchoredEPUBSurvivesMoveAndRejectsInvalidPositions() throws {
        let store = try DocumentStore(directory:root())
        var meta = CatalogMetadata(category:.book)
        meta.originalFileHash = "epub-version"
        let source = try store.createDocument(LibraryDocument(id:UUID().uuidString.lowercased(),kind:.epub,parentId:"root",name:"山间来信.epub",
            markdown:"",pdfPath:nil,revision:0,localGeneration:0,state:"active",purgeAt:nil,status:.pending,annotationsJSON:"[]",metadataJSON:try meta.json()))
        let position = EPUBLocation(path:"OPS/chapter3.xhtml",block:4,blockCount:8)
        XCTAssertThrowsError(try store.createCatalogNote(sourceID:source.id,quote:"木桥",fileHash:"old",insideBook:true,epub:position))
        XCTAssertThrowsError(try store.createCatalogNote(sourceID:source.id,quote:"木桥",fileHash:"epub-version",insideBook:true,
                                                        epub:EPUBLocation(path:"OPS/chapter3.xhtml",block:8,blockCount:8)))
        let note = try store.createCatalogNote(sourceID:source.id,quote:"木桥",fileHash:"epub-version",insideBook:true,epub:position)
        let saved = try store.placeNoteItem(id:note.id,in:.unfiled)
        XCTAssertEqual(saved.catalog.excerpts.first?.epub,position)
        XCTAssertEqual(saved.catalog.excerpts.first?.fileHash,"epub-version")
        XCTAssertThrowsError(try store.placeNoteItem(id:note.id,in:.book(source.id),expectedGeneration:note.localGeneration))
    }
    func testEncryptedJournalRestartPrivacyAndReplay() throws {
        let dir = try root(), keys = PersonalKeys()
        let journal = try PersonalJournal(directory: dir, keys: keys)
        let p = PersonalItem(.person, title: "林岚")
        let n = PersonalItem(.note, title: "密记",text: "personal-only-1689519",owner: p.id)
        let state = try journal.commit([p,n])
        XCTAssertTrue(state.matching(n.text).isEmpty)
        XCTAssertTrue(state.children(p.id, kind: .event).isEmpty)
        let (cursor,batch) = try journal.outgoing()
        XCTAssertEqual(cursor,0); XCTAssertEqual(batch.count,1)
        XCTAssertNil(batch[0].sealed.range(of: Data(n.text.utf8)))
        let reply = PersonalReply(devices: [],latest: 1,changes: batch)
        try journal.accept(reply, after: 0); try journal.accept(reply, after: 0)
        let restarted = try PersonalJournal(directory: dir, keys: keys)
        XCTAssertTrue(try restarted.outgoing().1.isEmpty)
        XCTAssertEqual(try restarted.snapshot().children(p.id,kind: .note).count,1)
        let other = try PersonalJournal(directory: root(), keys: PersonalKeys())
        XCTAssertThrowsError(try other.accept(reply, after: 0))
        XCTAssertEqual(try other.outgoing().0,0)
        XCTAssertThrowsError(try restarted.commit([n]))
        let family = try DocumentStore(directory: dir.appendingPathComponent("ordinary"))
        XCTAssertTrue(try family.search(query: n.text).isEmpty)
        XCTAssertTrue(try family.pending().isEmpty)
        XCTAssertThrowsError(try PersonalKeys(pairing: "mistyped"))
    }
    func testNewPrivateNoteWhileAnotherDeviceDeletesThePerson() throws {
        let keys = PersonalKeys()
        let a = try PersonalJournal(directory:root(),keys:keys)
        let b = try PersonalJournal(directory:root(),keys:keys)
        let person = PersonalItem(.person,title:"许棠")
        var saved = try XCTUnwrap(a.commit([person])[person.id])
        let first = PersonalReply(devices:[],latest:1,changes:try a.outgoing().1)
        try a.accept(first,after:0); try b.accept(first,after:0)
        saved.deleted = true
        try a.commit([saved])
        let note = PersonalItem(.note,title:"只给自己",text:"设备离线期间新增",owner:person.id)
        try b.commit([note])
        let merged = PersonalReply(devices:[],latest:3,changes:try a.outgoing().1 + b.outgoing().1)
        try a.accept(merged,after:1)
        let state = try a.snapshot()
        XCTAssertNil(state[note.id])
        XCTAssertTrue(state.items.isEmpty)
        XCTAssertThrowsError(try a.archive())
        let recovered = try a.commit(state.recoverablePeople)
        XCTAssertEqual(recovered.children(person.id,kind:.note).first?.text,note.text)
    }
    func testOfflineConflictAndIndependentAppend() throws {
        let keys = PersonalKeys()
        let a = try PersonalJournal(directory: root(),keys: keys)
        let grant = PersonalKeys.random()
        let joined = try PersonalKeys(pairing: keys.code(grant))
        XCTAssertFalse(keys.code(grant).contains(keys.secret.base64EncodedString()))
        XCTAssertThrowsError(try PersonalJournal(directory: root(), keys: joined))
        XCTAssertThrowsError(try joined.registered(wrapped: keys.wrapped(PersonalKeys.random())))
        let b = try PersonalJournal(directory: root(), keys: joined.registered(wrapped: keys.wrapped(grant)))
        let p = PersonalItem(.person, title: "小陈")
        var first = try XCTUnwrap(a.commit([p])[p.id])
        let initial = PersonalReply(devices: [], latest: 1, changes: try a.outgoing().1)
        try a.accept(initial, after: 0); try b.accept(initial, after: 0)
        var second = first
        first.city = "杭州"; second.city = "深圳"
        try a.commit([first, PersonalItem(.event,title:"见面",text:"A",owner:p.id)])
        try b.commit([second, PersonalItem(.event,title:"微信",text:"B",owner:p.id)])
        let changes = try a.outgoing().1 + b.outgoing().1
        let reply = PersonalReply(devices: [], latest: 3, changes: changes)
        try a.accept(reply, after: 1); try b.accept(reply, after: 1)
        let left = try a.snapshot(), right = try b.snapshot()
        XCTAssertEqual(left.conflicts,right.conflicts)
        XCTAssertEqual(left.children(p.id,kind:.event).count,2)
        let choices = try XCTUnwrap(left.conflicts.first)
        XCTAssertEqual(choices.count,2)
        try a.commit([choices[0]],resolving:Set(choices.compactMap(\.version)))
        XCTAssertTrue(try a.snapshot().conflicts.isEmpty)
    }
    func testLocalCitiesAndGlobalRanking() throws {
        XCTAssertEqual(PersonalCity.resolve("杭州市")?.name,"杭州")
        XCTAssertEqual(PersonalCity.resolve("Hangzhou")?.name,"杭州")
        XCTAssertNil(PersonalCity.resolve("未知地区"))
        XCTAssertNil(PersonalCity.resolve("浙江省"))
        let journal = try PersonalJournal(directory:root(),keys:PersonalKeys())
        var contacts = (1...31).map { PersonalItem(.person,title:"联系人"+String($0)) }
        for i in contacts.indices { contacts[i].city = "杭州" }
        contacts[30].closeness = 5
        let result = try journal.commit(contacts).matching("杭州")
        XCTAssertEqual(result.count,31)
        XCTAssertEqual(result.first?.id,contacts[30].id)
    }
    func testIntroductionPromisesAndAttendance() throws {
        let journal = try PersonalJournal(directory:root(), keys:PersonalKeys())
        let ref = PersonalItem(.person,title:"许棠")
        let initial = try journal.commit([ref])
        let person = try XCTUnwrap(initial.introduction("今天读书会许棠介绍我认识林岚，在杭州做声音设计，她想录桥下的水声"))
        XCTAssertEqual(person.introducedBy,ref.id)
        XCTAssertEqual(person.city,"杭州")
        XCTAssertEqual(person.job,"声音设计")
        XCTAssertNil(initial.introduction("小张介绍我认识林岚，在杭州做声音设计"))
        let task = try XCTUnwrap(PersonalItem.promise(in:"聊了旧地图，周五把扫描件发给她",owner:person.id))
        XCTAssertEqual(Calendar.current.component(.weekday,from:try XCTUnwrap(task.due)),6)
        let state = try journal.commit([person,task])
        XCTAssertEqual(state.matching("下周去杭州见谁").first?.id,person.id)
        XCTAssertEqual(state.matching("我答应给谁发过资料").first?.id,person.id)
        let gathering = PersonalItem(.gathering,title:"读书会")
        let first = PersonalItem.gatheringEvent(for:person.id,gathering:gathering)
        XCTAssertEqual(first.id,PersonalItem.gatheringEvent(for:person.id,gathering:gathering).id)
        XCTAssertNotEqual(first.id,PersonalItem.gatheringEvent(for:ref.id,gathering:gathering).id)
    }
    func testPrivateGreetingOnlySendsEnumeratedTopicAfterTwoChoices() throws {
        var p = PersonalItem(.person, title:"林岚", text:"楼下 308")
        p.contact = "secret-11257"
        p.topics = "林岚喜欢录音"
        XCTAssertNil(GreetingTopic.match(p))
        p.topics += "、录音"
        let topic = try XCTUnwrap(GreetingTopic.match(p))
        func request(_ enabled: Bool, _ confirmed: Bool, _ endpoint: String = "https://example.invalid/chat") throws -> URLRequest {
            try topic.request(enabled: enabled, confirmed: confirmed, endpoint: endpoint, model:"small", token:"key")
        }
        XCTAssertThrowsError(try request(false, true))
        XCTAssertThrowsError(try request(true, false))
        XCTAssertThrowsError(try request(true, true, "http://example.invalid"))
        XCTAssertThrowsError(try request(true, true, "https://example.invalid/?q=secret"))
        let data = try XCTUnwrap(request(true,true).httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        let input = try XCTUnwrap(payload["messages"] as? [[String:String]])
        XCTAssertEqual(input, [["role":"user","content":topic.prompt]])
        for value in [p.title,p.text,p.contact,p.topics,p.id.uuidString] {
            XCTAssertFalse(String(decoding:data,as:UTF8.self).contains(value))
        }
    }
    func testDraftReceiptAndBackupBoundaries() throws {
        let keys = PersonalKeys(), dir = try root()
        let store = try PersonalJournal(directory: dir, keys: keys)
        let p = PersonalItem(.person, title:"联络人")
        let first = try XCTUnwrap(store.commit([p])[p.id])
        let receipt = try XCTUnwrap(store.receipts().first)
        var note = PersonalItem(.note, title:"私人标题", text:"secret-72008", owner:p.id)
        try store.draft(note)
        XCTAssertEqual(try PersonalJournal(directory:dir, keys:keys).drafts(),[note])
        XCTAssertEqual(try store.outgoing().1.count,1)
        note = try XCTUnwrap(store.commit([note])[note.id])
        XCTAssertTrue(try store.drafts().isEmpty)
        XCTAssertThrowsError(try store.undo(receipt))
        var next = first
        next.city = "杭州"
        try store.commit([next])
        let change = try XCTUnwrap(store.receipts().first)
        XCTAssertThrowsError(try store.undo(change, now:change.date.addingTimeInterval(86_401)))
        XCTAssertEqual(try store.undo(change)[p.id]?.city,"")
        XCTAssertThrowsError(try store.undo(change))
        let backup = try store.archive()
        XCTAssertNil(backup.data.range(of:Data(note.text.utf8)))
        let restored = try PersonalJournal(directory:root(), keys:PersonalKeys())
        XCTAssertThrowsError(try restored.restore(data:backup.data,recovery:keys.secret.base64EncodedString()))
        XCTAssertTrue(try restored.snapshot().items.isEmpty)
        let state = try restored.restore(data:backup.data,recovery:backup.recovery)
        XCTAssertEqual(state.children(p.id,kind:.note).first?.text,note.text)
        XCTAssertThrowsError(try restored.restore(data:backup.data,recovery:backup.recovery))
        XCTAssertNotEqual(state[p.id]?.version,first.version)
        note.deleted = true
        try store.commit([note])
        XCTAssertNil(try store.snapshot()[note.id])
        XCTAssertEqual(try store.undo(XCTUnwrap(store.receipts().first))[note.id]?.title,note.title)
        try store.eraseLocal()
        XCTAssertTrue(try store.outgoing().1.isEmpty)
        XCTAssertTrue(try store.snapshot().items.isEmpty)
        XCTAssertEqual(try restored.snapshot()[note.id]?.title,note.title)
    }
    func testLivePrivatePairAndNativeNotebookSync() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["TEST_TOKENLIBRARY_URL"], let url = URL(string:input), url.host == "127.0.0.1",
              let user = env["TEST_TOKENLIBRARY_USER"], let password = env["TEST_TOKENLIBRARY_PASSWORD"] else {
            throw XCTSkip("Requires isolated localhost service")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureTransport.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let a = SyncClient(baseURL:url,session:session), b = SyncClient(baseURL:url,session:session)
        let login = try await a.login(username:user,password:password)
        let phone = try await b.login(username:user,password:password)
        let source = try DocumentStore(directory: root()), target = try DocumentStore(directory: root())
        _ = try await a.synchronize(store:source)
        let folder = try source.createNotebookItem(title:"独立目录",directory:true,rootID:login.rootId)
        let note = try source.createNotebookItem(title:"同步的测试笔记",home:.folder(folder.id),rootID:login.rootId)
        _ = try await a.synchronize(store:source)
        _ = try await b.synchronize(store:target)
        XCTAssertEqual(try target.loadDocument(id: note.id)?.catalog.noteHome,.folder(folder.id))
        XCTAssertEqual(try target.loadDocument(id:folder.id)?.isNoteDirectory,true)
        // Only this test session maps HTTPS requests to the disposable HTTP fixture.
        let secure = try XCTUnwrap(URL(string: input.replacingOccurrences(of:"http://",with:"https://")))
        a.baseURL = secure; b.baseURL = secure
        let macKeys = PersonalKeys()
        try await a.registerPeople(macKeys)
        let invite = try await a.invitePeople(macKeys)
        let phoneKeys = try await b.registerPeople(PersonalKeys(pairing: invite))
        let mac = try PersonalJournal(directory:root(),keys:macKeys)
        let handset = try PersonalJournal(directory:root(),keys:phoneKeys)
        let person = PersonalItem(.person,title:"程野")
        try mac.commit([person]); _ = try await mac.sync(using:a)
        _ = try await handset.sync(using:b)
        XCTAssertEqual(try handset.snapshot()[person.id]?.title,person.title)
        let secret = PersonalItem(.note,title:"本人专属",text:"私密片段",owner:person.id)
        try handset.commit([secret]); _ = try await handset.sync(using:b)
        _ = try await mac.sync(using:a)
        XCTAssertEqual(try mac.snapshot()[secret.id]?.text, secret.text)
        try await a.revokePeople(macKeys, device: XCTUnwrap(UUID(uuidString:phone.deviceId)))
        do { _ = try await handset.sync(using:b); XCTFail("revoked device could still read") }
        catch let failure as SyncFailure { XCTAssertEqual(failure.serverCode,"PERSONAL_REVOKED") }
        let secondCode = try await a.invitePeople(macKeys)
        let fresh = try await b.registerPeople(PersonalKeys(pairing:secondCode))
        let paired = try PersonalJournal(directory:root(),keys:fresh)
        _ = try await paired.sync(using:b)
        XCTAssertEqual(try paired.snapshot()[secret.id]?.text,secret.text)
        do { _ = try await handset.sync(using:b); XCTFail("old credential was accepted") }
        catch let failure as SyncFailure { XCTAssertEqual(failure.serverCode,"PERSONAL_DENIED") }
        try await a.erasePeople(macKeys)
        do { _ = try await paired.sync(using:b); XCTFail("deleted space remained readable") }
        catch let failure as SyncFailure { XCTAssertEqual(failure.serverCode,"PERSONAL_REVOKED") }
        b.baseURL = url
        _ = try await b.synchronize(store:target)
        XCTAssertEqual(try target.loadDocument(id:note.id)?.catalog.noteHome,.folder(folder.id))
    }
}

private final class FixtureTransport: URLProtocol, @unchecked Sendable {
    private var taskRef: URLSessionDataTask?
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == "https" && request.url?.host == "127.0.0.1" && request.url?.path == "/api/v1/sync/people"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var local = request
        var parts = URLComponents(url: request.url!,resolvingAgainstBaseURL:false)!
        parts.scheme = "http"; local.url = parts.url
        taskRef = URLSession.shared.dataTask(with: local) { [weak self] data,response,error in
            guard let self else { return }
            if let error { self.client?.urlProtocol(self,didFailWithError:error);return }
            if let response { self.client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed) }
            if let data { self.client?.urlProtocol(self,didLoad:data) }
            self.client?.urlProtocolDidFinishLoading(self)
        }
        taskRef?.resume()
    }
    override func stopLoading() { taskRef?.cancel() }
}
