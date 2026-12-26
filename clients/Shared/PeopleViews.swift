import SwiftUI
import LibraryCore
import Vision
import PhotosUI

struct PeopleSearchRows: View {
    @EnvironmentObject private var people: PeopleController
    let query: String
    let select: (UUID) -> Void
    var body: some View {
        let hits = people.library.matching(query)
        if people.unlocked && !hits.isEmpty {
            HStack {
                Text("人物 · \(hits.count)").foregroundStyle(LibraryPalette.muted)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(hits) { item in
                            Button { select(item.id) } label: { PersonRow(person: item).frame(maxWidth: 215) }
                        }
                    }
                }
            }.modifier(PersonalPrivacy())
        }
    }
}

struct PeopleHintButton: View {
    @EnvironmentObject private var people: PeopleController
    let document: LibraryDocument
    var context: () -> String = { "" }
    @State private var passage = ""
    @State private var showing = false
    @State private var selected: UUID?
    var body: some View {
        if people.unlocked {
            Button { passage = String(context().prefix(8000)); showing = true } label: { Label("想起谁", systemImage: "person.2") }.help("想起谁")
                .sheet(isPresented: $showing, onDismiss: { selected = nil; passage = "" }) {
                    NavigationStack {
                        if people.unlocked {
                            if let selected, let person = people.library[selected] {
                                ScrollView { PersonDetail(person: person).padding() }
                                    .toolbar { Button("返回") { self.selected = nil } }
                            } else {
                                let source = document.catalogTitle + " " + document.catalog.searchText + " " + (passage.isEmpty ? String(document.markdown.prefix(4000)) : passage)
                                let all = people.library.matching("")
                                let hits = all.compactMap { person -> (PersonalItem, [String])? in
                                    let tags = person.tags.filter { source.localizedStandardContains($0) }
                                    return tags.isEmpty ? nil : (person,tags)
                                }.sorted { $0.1.count > $1.1.count }
                                List {
                                    if !hits.isEmpty {
                                        Section("共同话题") {
                                            ForEach(Array(hits.prefix(5)), id: \.0.id) { person,tags in
                                                Button { selected = person.id } label: { PersonRow(person: person, detail: tags.joined(separator: "、")) }
                                            }
                                        }
                                    }
                                    Section("全部人物") {
                                        ForEach(all) { person in Button { selected = person.id } label: { PersonRow(person: person) } }
                                        if all.isEmpty { Text("还没有人物。") }
                                    }
                                }.navigationTitle("想起谁")
                                .toolbar { Button("完成") { showing = false } }
                            }
                        }
                    }.modifier(PersonalPrivacy()).frame(minWidth: 320, idealWidth: 520, minHeight: 400, idealHeight: 640)
                }
        }
    }
}

private struct PersonRow: View {
    let person: PersonalItem
    var detail: String? = nil
    var body: some View {
        HStack(spacing: 12) {
            Text(String(person.title.prefix(1))).font(.custom("Songti SC Bold",size: 19))
                .foregroundStyle(LibraryPalette.pine).frame(width: 42,height: 42).background(LibraryPalette.panel, in: Circle())
            VStack(alignment: .leading, spacing: 5) {
                Text(person.title).font(.body.weight(.medium)).lineLimit(1)
                Text(detail ?? person.byline).font(.callout).lineLimit(1).foregroundStyle(LibraryPalette.muted)
            }
            Spacer(minLength: 0)
        }.padding(10).contentShape(Rectangle())
    }
}

struct PeopleBrowser: View {
    @EnvironmentObject private var people: PeopleController
    let query: String
    let wide: Bool
    @State private var city = ""
    @State private var circle = ""
    @State private var distribution: PersonDistribution?
    @State private var tools = false
    @State private var pairing = false
    @State private var editor: PersonalItem?
    private var visible: [PersonalItem] {
        people.library.matching(query).filter { (city.isEmpty || $0.city == city) && (circle.isEmpty || $0.circle == circle) }
    }
    private var reminders: [(PersonalItem, Date, String)] { people.library.reminders() }
    var body: some View {
        Group {
            if !people.unlocked {
                VStack(spacing: 18) {
                    if people.busy || (!people.manuallyLocked && people.message == nil) {
                        ProgressView()
                    } else {
                        Image(systemName: people.manuallyLocked ? "lock" : "person.2").font(.largeTitle)
                        Button(people.manuallyLocked ? "解锁找人" : "重新打开") { Task { await people.unlock() } }
                            .buttonStyle(InkButtonStyle(prominent: true))
                    }
                    if let message = people.message { Text(message) }
                }.padding(.top, 90)
            } else if people.library.matching("").isEmpty {
                VStack(spacing: 20) {
                    Image(systemName: "person.2.fill").font(.largeTitle)
                        .foregroundStyle(LibraryPalette.pine).frame(width: 84, height: 84)
                        .background(LibraryPalette.panel, in: Circle())
                    Text("记下你认识的第一个人").font(.custom("Songti SC Bold", size: 24))
                    Text("一句话就够了，想起更多时再补上。").foregroundStyle(LibraryPalette.muted)
                    HStack(spacing: 12) {
                        Button("记一笔") { people.presentingCapture = true }.buttonStyle(InkButtonStyle(prominent: true))
                        Button("手动新建") { editor = PersonalItem(.person, title: "") }.buttonStyle(InkButtonStyle())
                    }
                    if !people.authorized && people.connected {
                        Button("从其他设备配对") { pairing = true }.foregroundStyle(LibraryPalette.pine)
                    } else if people.authorized {
                        Button("记录与待整理") { tools = true }
                    }
                }.padding(.top, 68)
            } else if wide {
                HStack(alignment: .top, spacing: 28) {
                    roster.frame(width: 275)
                    Divider()
                    if let selected = visible.first(where: { $0.id == people.selected }) ?? visible.first {
                        PersonDetail(person: selected).id(selected.id)
                    } else { Spacer() }
                }
            } else if let id = people.selected, let person = people.library[id] {
                VStack(alignment: .leading) {
                    Button { people.selected = nil } label: { Label("全部人物", systemImage: "chevron.left") }.frame(minHeight: 44)
                    PersonDetail(person: person).id(id)
                }
            } else { roster }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .modifier(PeopleAccess())
        .onChange(of: query) { people.selected = nil }
        .sheet(isPresented: $pairing) {
            NavigationStack {
                PersonalSettings()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("完成") { pairing = false } }
                    }
            }.frame(minWidth: 320, idealWidth: 480, minHeight: 360, idealHeight: 540)
        }
        .onChange(of: people.unlocked) { if !people.unlocked { tools = false; editor = nil; city = ""; circle = "" } }
        .sheet(item: $distribution) { mode in
            if people.unlocked {
                PersonDistributionView(mode: mode, entries: visible) { id in
                    people.selected = id
                    distribution = nil
                }
            }
        }
        .sheet(isPresented: $people.presentingCapture) { if people.unlocked { CapturePerson() } }
        .sheet(isPresented: $tools) { if people.unlocked { PeopleTools() } }
        .sheet(item: $editor) { PersonalEditor(item: $0) }
    }

    private var roster: some View {
        let all = people.library.matching("")
        let contacts = visible
        return LazyVStack(alignment: .leading, spacing: 3) {
            if let next = reminders.first {
                Button { tools = true } label: {
                    HStack {
                        Image(systemName: "clock")
                        VStack(alignment: .leading, spacing: 5) {
                            Text("近期约定 · \(reminders.count) 件").font(.headline)
                            Text(next.0.title + " · " + next.2).lineLimit(2).font(.callout)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                    }.foregroundStyle(LibraryPalette.pine).padding(14).background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 14))
                }.padding(.bottom, 14)
            }
            HStack {
                Menu {
                    Button("全部人物") { city = ""; circle = "" }
                    Button("圈子分布") { distribution = .circles }
                    Button("城市分布") { distribution = .cities }
                    Divider()
                    Menu("按城市") {
                        ForEach(Set(all.map(\.city)).sorted().filter { !$0.isEmpty }, id: \.self) { value in
                            Button(value) { city = value; circle = "" }
                        }
                    }
                    Menu("按圈子") {
                        ForEach(Set(all.map(\.circle)).sorted().filter { !$0.isEmpty }, id: \.self) { value in
                            Button(value) { circle = value; city = "" }
                        }
                    }
                } label: {
                    HStack {
                        Text((city + circle).isEmpty ? "全部人物" : city + circle).font(.custom("Songti SC Bold", size: 21))
                        Image(systemName: "chevron.down").font(.caption)
                    }
                }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                Spacer()
                Text("\(contacts.count) 人").foregroundStyle(LibraryPalette.muted)
                Button { tools = true } label: { Image(systemName: "ellipsis").frame(width: 44,height: 44) }.accessibilityLabel("约定、待整理和计划")
            }
            if people.library.conflicts.contains(where: { $0.first?.kind != .note }) {
                Button("有修改待核对") { tools = true }
            }
            if contacts.isEmpty { Text("没有匹配的人物").foregroundStyle(LibraryPalette.muted).padding(.top) }
            ForEach(contacts) { person in
                Button { people.selected = person.id } label: { PersonRow(person: person) }
                    .background(wide && (people.selected ?? contacts.first?.id) == person.id ? LibraryPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 11))
            }
            Text(people.status).font(.caption).foregroundStyle(LibraryPalette.muted).padding(.vertical, 10)
            Button("锁定人物") { people.lockManually() }.font(.callout)
        }
    }
}

private struct PersonDetail: View {
    @EnvironmentObject private var people: PeopleController
    let person: PersonalItem
    @State private var editor: PersonalItem?
    @State private var related: PersonalItem?
    @State private var greeting = false
    @State private var reviewNotes = false
    private var notes: [PersonalItem] { people.library.children(person.id, kind: .note) }
    private var tasks: [PersonalItem] { people.library.children(person.id, kind: .promise) }
    private var history: [PersonalItem] {
        (people.library.children(person.id, kind: .event) + tasks.filter { $0.completed != nil })
            .sorted { ($0.completed ?? $0.date) > ($1.completed ?? $1.date) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                Text(String(person.title.prefix(1))).font(.custom("Songti SC Bold",size: 30))
                    .foregroundStyle(LibraryPalette.pine).frame(width: 64,height: 64).background(LibraryPalette.selected, in: Circle())
                VStack(alignment: .leading, spacing: 5) {
                    Text(person.title).font(.custom("Songti SC Bold", size: 30))
                    Text(person.byline).foregroundStyle(LibraryPalette.muted)
                }
                Spacer()
                Menu {
                    Button("查看与编辑资料") { editor = person }
                    Button("添加约定") { editor = PersonalItem(.promise, title: "", owner: person.id) }
                    Button("准备问候") { greeting = true }
                    Button("私人笔记回执") { reviewNotes = true }
                    Menu("生日与回访提醒") {
                        ForEach([7,30], id: \.self) { days in
                            Button("延后 \(days) 天") {
                                var updated = person
                                updated.snoozedUntil = Calendar.current.date(byAdding: .day, value: days, to: Date())
                                _ = people.save([updated])
                            }
                        }
                        if person.snoozedUntil != nil {
                            Button("恢复提醒") {
                                var updated = person
                                updated.snoozedUntil = nil
                                _ = people.save([updated])
                            }
                        }
                    }
                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).accessibilityLabel("人物资料")
            }
            if !person.text.isEmpty { Text(person.text).lineSpacing(6).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            if !person.focus.isEmpty { Text(person.focus).lineSpacing(6).fixedSize(horizontal: false, vertical: true) }
            ForEach(tasks.filter { $0.completed == nil }) { task in
                Button { editor = task } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "circle")
                        VStack(alignment: .leading, spacing: 5) {
                            Text(task.title).fontWeight(.medium).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            Text("答应过的事 · " + dueLabel(task.due ?? task.date))
                                .font(.callout).foregroundStyle(LibraryPalette.muted)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                    }.padding(16).foregroundStyle(LibraryPalette.pine).background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            heading("私人笔记", "新建") { editor = PersonalItem(.note, title: "", owner: person.id) }
            if notes.isEmpty { Text("只有你能在这里查看这些笔记。").font(.callout).foregroundStyle(LibraryPalette.muted) }
            VStack(spacing: 0) {
                ForEach(notes) { note in
                    let draft = people.drafts.first { $0.id == note.id }
                    Button { editor = draft ?? note } label: {
                        NotebookLabel(title: note.title, detail: draft.map { "本机草稿 · " + $0.text } ?? note.text)
                    }
                    Divider()
                }
                ForEach(people.drafts.filter { $0.kind == .note && $0.owner == person.id && people.library[$0.id] == nil }) { draft in
                    Button { editor = draft } label: { NotebookLabel(title: "本机草稿 · " + draft.title, detail: draft.text) }
                }
            }
            if people.library.conflicts.contains(where: { $0.first?.kind == .note && $0.first?.owner == person.id }) {
                Button("有私人笔记待核对") { reviewNotes = true }
            }
            heading("最近往来", "追加一句") { editor = PersonalItem(.event, title: "往来", owner: person.id) }
            ForEach(history) { row in
                Button { editor = row } label: {
                    VStack(alignment: .leading,spacing: 6) {
                        Text((row.completed ?? row.date).formatted(date: .abbreviated, time: .shortened) + " · " + (row.completed == nil ? row.title : "完成约定"))
                            .font(.callout).foregroundStyle(LibraryPalette.muted)
                        Text(row.completed == nil ? row.text : row.title).multilineTextAlignment(.leading).lineSpacing(5)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
            }
            if let id = person.introducedBy, let ref = people.library[id] {
                Text("引荐人").foregroundStyle(LibraryPalette.muted)
                Button { related = ref } label: { PersonRow(person: ref) }
            }
            let introductions = people.library.matching("").filter { $0.introducedBy == person.id }
            if !introductions.isEmpty {
                Text("经此人认识").foregroundStyle(LibraryPalette.muted)
                ForEach(introductions) { item in Button { related = item } label: { PersonRow(person: item) } }
            }
        }.frame(maxWidth: 770, alignment: .topLeading).modifier(PersonalPrivacy())
        .sheet(item: $editor) { PersonalEditor(item: $0) }
        .sheet(isPresented: $greeting) { if people.unlocked { PrivateGreeting(person: person) } }
        .sheet(isPresented: $reviewNotes) {
            if people.unlocked {
                NavigationStack {
                    List { PersonalReview(owner: person.id) }
                        .navigationTitle("私人笔记 · 最近 24 小时")
                        .toolbar { Button("完成") { reviewNotes = false } }
                }.frame(minWidth: 320, idealWidth: 510, minHeight: 370).modifier(PersonalPrivacy())
            }
        }
        .sheet(item: $related) { item in
            if let active = people.library[item.id], people.unlocked {
                NavigationStack {
                    ScrollView { PersonDetail(person: active).padding() }
                        .toolbar { Button("返回") { related = nil } }
                }.frame(minWidth: 320, idealWidth: 540, minHeight: 400, idealHeight: 650)
            }
        }
    }
    private func dueLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "今天" }
        if Calendar.current.isDateInTomorrow(date) { return "明天" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
    private func heading(_ name: String, _ action: String, run: @escaping () -> Void) -> some View {
        HStack {
            Text(name).font(.custom("Songti SC Bold",size: 20))
            Spacer()
            Button(action, systemImage: "plus", action: run).foregroundStyle(LibraryPalette.pine).frame(minHeight: 44)
        }.overlay(alignment: .bottom) { Divider() }
    }
}

private struct PersonalEditor: View {
    @EnvironmentObject private var people: PeopleController
    @Environment(\.dismiss) private var dismiss
    @State var item: PersonalItem
    @State private var deleting = false
    @State private var finished = false
    @State private var error: String?
    private var name: String {
        switch item.kind {
        case .person: "人物资料"
        case .note: "私人笔记"
        case .event: "最近往来"
        case .promise: "答应过的事"
        case .inbox: "待整理"
        case .plan: "计划"
        case .gathering: "聚会"
        }
    }
    private var members: [PersonalItem] { people.library.matching("").filter { $0.id != item.id } }
    var body: some View {
        NavigationStack {
            if people.unlocked {
                VStack(alignment: .leading) {
                    if let error {
                        Text(error).foregroundStyle(.red).padding(.horizontal)
                        if item.kind == .note && item.version != people.library[item.id]?.version {
                            Button("将本机草稿另存为私人笔记") {
                                let copy = PersonalItem(.note, title: item.title + " · 本机副本", text: item.text, owner: item.owner)
                                if people.save([copy]) {
                                    finished = true
                                    people.discardDraft(item.id)
                                    dismiss()
                                }
                            }.padding(.horizontal)
                        }
                    }
                    if item.kind == .note {
                        VStack(alignment: .leading, spacing: 14) {
                            if let owner = item.owner.flatMap({ people.library[$0] }) {
                                Label(owner.title + " · 仅自己可见", systemImage: "lock").foregroundStyle(LibraryPalette.muted)
                            }
                            TextField("标题",text: $item.title).font(.custom("Songti SC Bold",size: 26)).textFieldStyle(.plain)
                            Divider()
                            TextEditor(text: $item.text).font(.body).lineSpacing(6).scrollContentBackground(.hidden)
                            deleteAction
                        }.padding(22).background(LibraryPalette.paper)
                    } else {
                        Form {
                            TextField(item.kind == .person ? "姓名或称呼" : item.kind == .event ? "方式" : "标题", text: $item.title)
                            if item.kind == .person { personFields }
                            if item.kind == .event || item.kind == .gathering { DatePicker("时间", selection: $item.date) }
                            if item.kind == .plan || item.kind == .promise { dueFields }
                            Section(item.kind == .person ? "怎么认识的" : "内容") {
                                TextEditor(text: $item.text).frame(minHeight: 112).lineSpacing(5)
                            }
                            if item.kind == .gathering || item.kind == .plan { participantFields }
                            if item.kind == .promise && item.completed == nil {
                                Button("已完成，记入往来") { item.completed = Date(); save() }
                                Button("延后 7 天") {
                                    item.due = Calendar.current.date(byAdding: .day, value: 7, to: max(item.due ?? Date(), Date()))
                                    save()
                                }
                            }
                            deleteAction
                        }.formStyle(.grouped)
                    }
                }
                .navigationTitle(name)
                .onChange(of: item) { if item.kind == .note && !finished { people.storeDraft(item) } }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { finished = true; people.discardDraft(item.id); dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("完成", action: save).keyboardShortcut(.defaultAction) }
                }
                .interactiveDismissDisabled()
                .alert("删除这条私人记录？", isPresented: $deleting) {
                    Button("取消", role: .cancel) {}
                    Button("删除", role: .destructive) { remove() }
                } message: {
                    Text(item.kind == .person ? "此人的私人笔记、往来和约定将一并删除。书架与普通笔记不受影响。" : "删除会同步到已授权设备。")
                }
            }
        }.modifier(PersonalPrivacy()).frame(minWidth: 315, idealWidth: 540, minHeight: 380, idealHeight: 620)
    }
    @ViewBuilder private var deleteAction: some View {
        if item.version != nil { Button("删除" + name, role: .destructive) { deleting = true } }
    }
    @ViewBuilder private var personFields: some View {
        TextField("别名", text: $item.alias)
        TextField("城市", text: $item.city)
        TextField("职业", text: $item.job)
        TextField("圈子", text: $item.circle)
        TextField("联系方式", text: $item.contact)
        TextField("关系", text: $item.relationship)
        Picker("亲疏", selection: $item.closeness) {
            Text("不分类").tag(Int?.none)
            ForEach(1...5, id: \.self) { value in
                Text(PersonDistribution.tiers[value-1]).tag(Optional(value))
            }
        }
        TextField("话题，用顿号分隔", text: $item.topics)
        TextField("技能", text: string(\.skills))
        TextField("最近在忙什么", text: $item.focus, axis: .vertical)
        Picker("引荐人", selection: $item.introducedBy) {
            Text("无").tag(UUID?.none)
            ForEach(members) { p in Text(p.title + " " + p.city).tag(Optional(p.id)) }
        }
        Picker("联系节奏", selection: $item.intervalDays) {
            Text("自然联系").tag(0)
            ForEach([30,90,365],id: \.self) { Text("每 \($0) 天").tag($0) }
        }
        Toggle("生日提醒", isOn: Binding(get: { item.birthday != nil }, set: { item.birthday = $0 ? Date() : nil }))
        if item.birthday != nil { DatePicker("生日", selection: Binding(get: { item.birthday ?? Date() }, set: { item.birthday = $0 }), displayedComponents: .date) }
    }
    @ViewBuilder private var dueFields: some View {
        DatePicker("到期", selection: Binding(get: { item.due ?? Date() }, set: { item.due = $0 }), displayedComponents: .date)
        if let date = item.completed { Text("已于 " + date.formatted() + " 完成") }
    }
    private func string(_ key: WritableKeyPath<PersonalItem,String?>) -> Binding<String> {
        Binding(get: { item[keyPath: key] ?? "" }, set: { item[keyPath: key] = $0 })
    }
    @ViewBuilder private var participantFields: some View {
        if item.kind == .plan {
            TextField("进展阶段", text: string(\.phase))
            TextField("衡量标准", text: string(\.outcome))
            TextField("我能提供的帮助", text: string(\.offered))
            TextField("顾问建议与复盘", text: string(\.role), axis: .vertical)
            Picker("优先级",selection: Binding(get: { item.priority ?? 1 }, set: { item.priority = $0 })) {
                Text("低").tag(0)
                Text("普通").tag(1)
                Text("高").tag(2)
            }
        } else {
            TextField("主宾", text: string(\.role))
            TextField("后续跟进", text: string(\.outcome), axis: .vertical)
            DisclosureGroup("已邀请") {
                ForEach(members) { p in
                    Toggle(p.title + " " + p.city, isOn: Binding(get: { item.invited?.contains(p.id) == true }, set: { selected in
                        var ids = (item.invited ?? []).filter { $0 != p.id }
                        if selected { ids.append(p.id) }
                        item.invited = ids
                    }))
                }
            }
        }
        Section(item.kind == .plan ? "可以请教的人" : "实际出席") {
            ForEach(members) { p in
                Toggle(p.title + " " + p.city, isOn: Binding(get: { item.members.contains(p.id) }, set: { selected in
                    item.members.removeAll { $0 == p.id }
                    if selected { item.members.append(p.id) }
                })).disabled(item.completed != nil && item.kind == .gathering)
            }
        }
        if item.completed == nil {
            Button(item.kind == .plan ? "完成计划" : "结束聚会，记入出席者往来") {
                item.completed = Date()
                save()
            }.disabled(item.kind == .gathering && item.members.isEmpty)
        } else { Text("已完成") }
    }
    private func save() {
        item.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.kind == .note && item.title.isEmpty { item.title = String(item.text.prefix(32)).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !item.title.isEmpty, item.kind != .event || !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "请先填写内容。"; return
        }
        if item.kind == .promise || item.kind == .plan { item.due = item.due ?? Date() }
        var changes = [item]
        if item.kind == .gathering && item.completed != nil && people.library[item.id]?.completed == nil {
            for id in Set(item.members) {
                let event = PersonalItem.gatheringEvent(for: id, gathering: item)
                if people.library[event.id] == nil { changes.append(event) }
            }
        }
        if item.kind == .event, item.version == nil, let owner = item.owner,
           let promise = PersonalItem.promise(in: item.text, owner: owner) { changes.append(promise) }
        if people.save(changes) {
            finished = true
            if item.kind == .person { people.selected = item.id }
            dismiss()
        } else { error = people.message }
    }
    private func remove() {
        var items = [item]
        if item.kind == .person {
            items += people.library.items.filter { $0.owner == item.id }
        }
        let removed = items.map { entry in var copy = entry; copy.deleted = true; return copy }
        if people.save(removed) { finished = true; dismiss() } else { error = people.message }
    }
}

private struct CapturePerson: View {
    @EnvironmentObject private var people: PeopleController
    @Environment(\.dismiss) private var dismiss
    @State private var raw = ""
    @State private var suggested: [PersonalItem] = []
    @State private var scratch = PersonalItem(.inbox, title: "未完成的记录")
    var draft: PersonalItem? = nil
    @State private var name = ""
    @State private var choosing = false
    @State private var photo: PhotosPickerItem?
    @State private var scanning = false
    @State private var problem: String?
    @FocusState private var focus: Bool
    var inbox: PersonalItem? = nil
    private var text: String { raw.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var candidates: [PersonalItem] { people.library.candidates(for: text) }
    var body: some View {
        NavigationStack {
            if people.unlocked {
                Form {
                    Section("认识了谁，聊了什么") {
                        TextEditor(text: $raw).focused($focus).frame(minHeight: 110).lineSpacing(5)
                            .onChange(of: raw) {
                                choosing = false
                                suggested = []
                                problem = nil
                                if inbox == nil && raw != scratch.text {
                                    scratch.text = raw
                                    if text.isEmpty { people.discardDraft(scratch.id) } else { people.storeDraft(scratch) }
                                }
                            }
                        if scanning {
                            ProgressView("正在本机识别…")
                        } else {
                            PhotosPicker(selection: $photo, matching: .images) {
                                Label("从名片或图片识别文字", systemImage: "text.viewfinder")
                            }
                        }
                        Text("例如，今天认识了程野，杭州，做建筑摄影").font(.caption).foregroundStyle(LibraryPalette.muted)
                    }
                    if !suggested.isEmpty {
                        Section("只查找，不写入记录") {
                            ForEach(suggested) { person in
                                Button { people.selected = person.id; people.discardDraft(scratch.id); dismiss() } label: {
                                    PersonRow(person: person)
                                }
                            }
                        }
                    }
                    if choosing {
                        Section("选择已有的人") {
                            ForEach(candidates.isEmpty ? people.library.matching("") : candidates) { p in
                                Button { record(p) } label: { PersonRow(person: p) }
                            }
                        }
                        Section("也可以新建") {
                            TextField("姓名或称呼",text: $name)
                            Button("记为新人") { create() }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    if inbox == nil { Button("先留在待整理") { finish([PersonalItem(.inbox, title: "待整理", text: text)]) }.disabled(text.isEmpty) }
                    if let problem { Text(problem).foregroundStyle(.red) }
                }.formStyle(.grouped)
                .navigationTitle("记一笔")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { people.discardDraft(scratch.id); dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("记下") { submit() }.disabled(text.isEmpty || choosing).keyboardShortcut(.return, modifiers: .command)
                    }
                }
                .onAppear {
                    if let draft { scratch = draft }
                    raw = inbox?.text ?? scratch.text
                    focus = true
                }
                .interactiveDismissDisabled(!text.isEmpty)
                .task(id: photo) { await recognize() }
            }
        }.frame(minWidth: 320,idealWidth: 490,minHeight: 350,idealHeight: 540).modifier(PersonalPrivacy())
    }
    private func recognize() async {
        guard let photo else { return }
        scanning = true
        defer { scanning = false }
        do {
            guard let bytes = try await photo.loadTransferable(type: Data.self) else { throw PersonalError.invalid }
            try Task.checkCancellation()
            let result = try await Task.detached(priority: .userInitiated) {
                let request = VNRecognizeTextRequest()
                request.recognitionLanguages = ["zh-Hans","en-US"]
                request.recognitionLevel = .accurate
                try VNImageRequestHandler(data: bytes, options: [:]).perform([request])
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            }.value
            guard !result.isEmpty else { throw PersonalError.invalid }
            if people.unlocked && !Task.isCancelled {
                raw = [raw,result].filter { !$0.isEmpty }.joined(separator: "\n")
                problem = "请核对识别出的文字后再保存。"
            }
        } catch {
            if !Task.isCancelled { problem = "没有识别到文字，可以手动填写。" }
        }
    }
    private func submit() {
        focus = false
        let deletion = ["删除","移除","删掉"].contains { text.contains($0) }
        if deletion || text.hasSuffix("？") || text.hasSuffix("?") || ["谁","下周去","帮我回忆"].contains(where:text.hasPrefix) {
            people.discardDraft(scratch.id)
            let matches = people.library.matching(text)
            suggested = matches.isEmpty ? candidates : matches
            problem = deletion ? "没有写入。删除需要在人物资料中确认。" : (suggested.isEmpty ? "没有找到符合条件的人物，未写入。" : nil)
            return
        }
        if text.contains("介绍我认识") {
            if let person = people.library.introduction(text) {
                if people.library.candidates(for: person.title).isEmpty {
                    finish([person], person: person.id)
                    return
                }
                name = person.title
            }
            choosing = true
            return
        }
        if let match = text.firstMatch(of: /^(?:今天|昨天)?(?:刚)?(?:新)?认识了?([\u{4e00}-\u{9fff}]{2,4})(?:[，,。 ]|$)/) {
            name = String(match.1)
            if candidates.isEmpty { create(); return }
        } else if candidates.count == 1, let person = candidates.first {
            record(person); return
        }
        choosing = true
    }
    private func record(_ person: PersonalItem) {
        let time = text.hasPrefix("昨天") ? Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date() : Date()
        var entries: [PersonalItem] = []
        if ["喜欢","擅长","最近在"].contains(where: { text.contains($0) }) &&
            !["聊","见面","通话","说","问","发来"].contains(where: { text.contains($0) }) {
            var profile = person
            profile.focus = [person.focus,text].filter { !$0.isEmpty }.joined(separator: "\n")
            entries = [profile]
        } else {
            entries = [PersonalItem(.event, title: "往来", text: text, owner: person.id, date: time)]
        }
        if let promise = PersonalItem.promise(in: text, owner: person.id) { entries.append(promise) }
        finish(entries, person: person.id)
    }
    private func create() {
        var p = PersonalItem(.person, title: name.trimmingCharacters(in: .whitespacesAndNewlines), text: text)
        let parts = text.components(separatedBy: CharacterSet(charactersIn: "，,"))
        if parts.count >= 3, parts[1].count <= 8 {
            p.city = parts[1]
            p.job = parts[2].hasPrefix("做") ? String(parts[2].dropFirst()) : parts[2]
        }
        finish([p], person: p.id)
    }
    private func finish(_ entries: [PersonalItem], person: UUID? = nil) {
        var changes = entries
        if var inbox { inbox.deleted = true; changes.append(inbox) }
        if people.save(changes) {
            people.discardDraft(scratch.id)
            people.selected = person
            dismiss()
        } else { problem = people.message }
    }
}

private struct PeopleTools: View {
    @EnvironmentObject private var people: PeopleController
    @Environment(\.dismiss) private var dismiss
    @State private var editor: PersonalItem?
    @State private var retry: PersonalItem?
    @State private var draft: PersonalItem?
    var body: some View {
        NavigationStack {
            List {
                Section("近期约定与提醒") {
                    let reminders = people.library.reminders()
                    ForEach(reminders.indices, id: \.self) { i in
                        let row = reminders[i]
                        Button(row.0.title + " · " + row.2 + " · " + row.1.formatted(date: .abbreviated, time: .omitted)) {
                            people.selected = row.0.id; dismiss()
                        }
                    }
                    ForEach(people.library.items.filter { task in
                        task.kind == .promise && task.completed == nil && !reminders.contains {
                            $0.0.id == task.owner && $0.1 == task.due && $0.2 == task.title
                        }
                    }) { task in
                        Button(task.title) { editor = task }
                    }
                }
                if !people.library.recoverablePeople.isEmpty {
                    Section("删除人物后，另一台设备又写入了记录") {
                        ForEach(people.library.recoverablePeople) { p in
                            Button("恢复" + p.title + "并查看") {
                                if people.save([p]) { people.selected = p.id; dismiss() }
                            }
                        }
                    }
                }
                Section("待整理") {
                    ForEach(people.drafts.filter { $0.kind == .inbox }) { item in
                        Button("本机草稿 · " + String(item.text.prefix(32))) { draft = item }
                    }
                    ForEach(people.library.items.filter { $0.kind == .inbox }) { item in
                        Button(item.text) { retry = item }
                    }
                    Button("手动新建人物") { editor = PersonalItem(.person, title: "") }
                }
                Section("计划与聚会") {
                    ForEach(people.library.items.filter { $0.kind == .plan || $0.kind == .gathering }) { item in
                        Button(item.title + (item.completed == nil ? "" : " · 已完成")) { editor = item }
                    }
                    Button("新建计划") { editor = PersonalItem(.plan, title: "") }
                    Button("新建聚会") { editor = PersonalItem(.gathering, title: "") }
                }
                Section("最近 24 小时") {
                    PersonalReview(owner: nil)
                }
                if let message = people.message { Text(message).foregroundStyle(.red) }
            }.navigationTitle("人物")
            .toolbar { Button("完成") { dismiss() } }
            .sheet(item: $editor) { PersonalEditor(item: $0) }
            .sheet(item: $draft) { CapturePerson(draft: $0) }
            .sheet(item: $retry) { CapturePerson(inbox: $0) }
        }.frame(minWidth: 320, idealWidth: 500, minHeight: 410, idealHeight: 640).modifier(PersonalPrivacy())
    }
}

private struct PrivateGreeting: View {
    let person: PersonalItem
    @EnvironmentObject private var people: PeopleController
    @Environment(\.dismiss) private var dismiss
    @State private var greeting = ""
    @State private var modelSheet = false
    var body: some View {
        NavigationStack {
            Form {
                TextEditor(text: $greeting).frame(minHeight: 120)
                Text("仅供自己修改，不会自动发送。").font(.caption)
                Button("复制问候语") {
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(greeting, forType: .string)
                    #else
                    UIPasteboard.general.setItems([["public.utf8-plain-text":greeting]], options: [.localOnly:true, .expirationDate:Date().addingTimeInterval(120)])
                    #endif
                }.disabled(greeting.isEmpty)
                if people.allowExternal {
                    if let topic = GreetingTopic.match(person) {
                        Button("预览脱敏片段") { modelSheet = true }
                            .sheet(isPresented: $modelSheet) { GreetingReview(topic: topic, greeting: $greeting) }
                    } else { Text("没有可安全概括的话题，使用本机问候语。").font(.caption) }
                }
                Button("已联系，记入往来") {
                    if people.save([PersonalItem(.event, title: "问候", text: greeting, owner: person.id)]) { dismiss() }
                }.disabled(greeting.isEmpty)
            }.formStyle(.grouped).navigationTitle("准备问候")
                .toolbar { Button("返回") { dismiss() } }
                .onAppear {
                    greeting = person.tags.first.map { "最近又想起我们聊过的「" + $0 + "」，想听听你最近有什么新发现。" } ?? "好久不见，最近怎么样？有空一起喝杯咖啡吧。"
                }
        }.frame(minWidth: 310, idealWidth: 470, minHeight: 320).modifier(PersonalPrivacy())
            .onChange(of: people.unlocked) { if !people.unlocked { greeting = ""; dismiss() } }
    }
}

/// Notes, their local drafts and conflict previews are scoped to the person's page.
private struct PersonalReview: View {
    @EnvironmentObject private var people: PeopleController
    let owner: UUID?
    @State private var undo: PersonalReceipt?
    @State private var review = false
    private var conflicts: [[PersonalItem]] {
        people.library.conflicts.filter { versions in
            guard let entry = versions.first else { return false }
            return owner == nil ? entry.kind != .note : entry.kind == .note && entry.owner == owner
        }
    }
    private var recent: [PersonalReceipt] {
        people.receipts.filter { receipt in
            if let owner { return receipt.entries.allSatisfy { $0.kind == .note && $0.owner == owner } }
            return !receipt.entries.contains(where: { $0.kind == .note }) || receipt.entries.contains(where: { $0.kind == .person })
        }
    }
    var body: some View {
        ForEach(conflicts, id: \.first?.id) { versions in
            Text("两台设备同时修改，请选择保留的版本").font(.headline)
            ForEach(versions, id: \.version) { version in
                Button {
                    _ = people.save([version], resolving: Set(versions.compactMap(\.version)))
                } label: {
                    VStack(alignment: .leading) {
                        Text((version.deleted ? "已删除 · " : "") + version.title + " · " + version.edited.formatted())
                        Text(version.text + " " + version.byline).font(.callout)
                    }
                }
            }
        }
        if owner == nil {
            Button(review ? "收起回执" : "查看记录回执") {
                people.loadReceipts()
                review.toggle()
            }.font(.callout)
        }
        if review || owner != nil {
            if recent.isEmpty { Text("最近 24 小时没有修改").font(.caption) }
            ForEach(recent) { receipt in
                if let item = receipt.entries.first(where: { owner != nil || $0.kind != .note }) {
                    HStack {
                        VStack(alignment: .leading) {
                            Text((item.deleted ? "删除 · " : "") + item.title).lineLimit(1)
                            if !item.deleted && !item.text.isEmpty { Text(item.text).font(.callout).lineLimit(2) }
                            Text(receipt.date.formatted()).font(.caption).foregroundStyle(LibraryPalette.muted)
                        }
                        Spacer()
                        Button("撤销") { undo = receipt }
                    }
                }
            }
            if let message = people.message { Text(message).foregroundStyle(.red) }
        }
        Color.clear.frame(height: 0).onAppear { if owner != nil { people.loadReceipts() } }
            .alert("撤销这次修改？", isPresented: Binding(get: { undo != nil }, set: { if !$0 { undo = nil } }), presenting: undo) { receipt in
                Button("取消", role: .cancel) {}
                Button("撤销修改", role: .destructive) { people.undo(receipt) }
            } message: { receipt in Text("将一起撤销这次操作涉及的 \(receipt.entries.count) 条记录。有后续修改时会停止。") }
    }
}

private struct GreetingReview: View {
    let topic: GreetingTopic
    @Binding var greeting: String
    @EnvironmentObject private var people: PeopleController
    @Environment(\.dismiss) private var dismiss
    @State private var endpoint = ""
    @State private var model = ""
    @State private var token = ""
    @State private var result = ""
    @State private var problem = false
    @State private var worker: Task<Void,Never>?
    var body: some View {
        NavigationStack {
            if people.unlocked && people.allowExternal {
                Form {
                    Section("接收方 · 兼容 Chat Completions") {
                        TextField("完整 HTTPS 接口地址", text: $endpoint)
                        TextField("模型名", text: $model)
                        SecureField("接口密钥，仅本次使用", text: $token)
                    }.disabled(worker != nil)
                    Section("仅发送以下内容和模型名") {
                        Text(topic.prompt)
                        Text("脱敏后仍可能从语境识别人。请先核对接收方。").font(.caption)
                        Button("确认发送给 " + (URL(string: endpoint)?.host ?? "所填接口")) { send() }
                            .disabled(worker != nil || endpoint.isEmpty || model.isEmpty)
                    }
                    if worker != nil { ProgressView() }
                    if problem { Text("请求未完成，保留原有问候语。").foregroundStyle(.red) }
                    if !result.isEmpty {
                        Section("候选问候语") {
                            Text(result)
                            Button("采用这句") { greeting = result; dismiss() }
                        }
                    }
                }.formStyle(.grouped).navigationTitle("外部润色")
                .toolbar { Button("取消") { dismiss() } }
            }
        }.modifier(PersonalPrivacy()).frame(minWidth: 320, idealWidth: 490, minHeight: 450)
            .onDisappear { worker?.cancel(); token = "" }
    }
    private func send() {
        guard people.unlocked, people.allowExternal, worker == nil else { return }
        problem = false; result = ""
        worker = Task {
            defer { worker = nil }
            do {
                let suggestion = try await topic.suggestion(enabled: people.unlocked && people.allowExternal,
                    confirmed: true, endpoint: endpoint, model: model, token: token)
                if !Task.isCancelled && people.unlocked && people.allowExternal { result = suggestion }
            } catch { problem = true }
        }
    }
}

private enum PersonDistribution: String, Identifiable {
    case circles = "圈子分布", cities = "城市分布"
    static let tiers = ["听说过","认识","朋友","好友","挚友"]
    var id: String { rawValue }
}

private struct PersonDistributionView: View {
    let mode: PersonDistribution
    let entries: [PersonalItem]
    let choose: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var filter: String?
    private var grouped: [String:[PersonalItem]] {
        Dictionary(grouping: entries) { person in
            if mode == .circles { return person.circle.isEmpty ? "未分类" : person.circle }
            if person.city.isEmpty { return "城市未填" }
            return PersonalCity.resolve(person.city)?.name ?? person.city
        }
    }
    var body: some View {
        let groups = grouped
        let labels = groups.keys.sorted()
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    let subset = filter.flatMap { groups[$0] } ?? entries
                    if mode == .cities {
                        CityPlot(entries: subset)
                        Text("仅按城市标注，未匹配的城市保留在名单。地名来自 GeoNames · CC BY 4.0")
                            .font(.caption).foregroundStyle(LibraryPalette.muted)
                    } else {
                        CirclePlot(entries: subset)
                        Text("由内向外为挚友、好友、朋友、认识、听说过。未选亲疏的人保留在名单。")
                            .font(.caption).foregroundStyle(LibraryPalette.muted)
                    }
                    ScrollView(.horizontal, showsIndicators:false) {
                        HStack {
                            toggle(label: nil, count: entries.count)
                            ForEach(labels,id:\.self) { label in
                                toggle(label: label, count: groups[label]?.count ?? 0)
                            }
                        }
                    }
                    ForEach(labels.filter { filter == nil || filter == $0 }, id:\.self) { label in
                        Text(label).font(.custom("Songti SC Bold",size:20))
                        ForEach(groups[label] ?? []) { person in
                            Button { choose(person.id) } label: { PersonRow(person:person) }
                            Divider()
                        }
                    }
                }.padding(20)
            }
            .background(LibraryPalette.paper).foregroundStyle(LibraryPalette.ink).buttonStyle(ShelfButtonStyle())
            .navigationTitle(mode.rawValue).toolbar { Button("完成") { dismiss() } }
        }.modifier(PersonalPrivacy()).frame(minWidth:320,idealWidth:600,minHeight:460,idealHeight:690)
    }
    private func toggle(label:String?,count:Int) -> some View {
        Button { filter = label } label: {
            Text((label ?? "全部") + " · \(count)").padding(.horizontal,12).frame(minHeight:44)
                .background(filter == label ? LibraryPalette.selected : LibraryPalette.panel,in:Capsule())
        }
    }
}

private struct CirclePlot: View {
    let entries: [PersonalItem]
    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x:size.width/2, y:size.height/2)
            let radius = min(center.x,center.y)-12
            for tier in 1...5 {
                let r = radius * CGFloat(6-tier)/5
                let ring = CGRect(x:center.x-r,y:center.y-r,width:2*r,height:2*r)
                context.stroke(Path(ellipseIn:ring),with:.color(LibraryPalette.pine.opacity(0.2)),lineWidth:1)
                let members = entries.filter { $0.closeness == tier }.sorted { $0.circle < $1.circle }
                for (i,p) in members.enumerated() {
                    let angle = 2 * Double.pi * Double(i)/Double(members.count) + Double(tier)*0.75
                    let point = CGPoint(x:center.x+r*cos(angle),y:center.y+r*sin(angle))
                    let showLabel = 2 * Double.pi * r / Double(members.count) > 30
                    let diameter:CGFloat = showLabel ? 24 : 6
                    let frame = CGRect(x:point.x-diameter/2,y:point.y-diameter/2,width:diameter,height:diameter)
                    context.fill(Path(ellipseIn:frame),with:.color(LibraryPalette.pine))
                    if showLabel { context.draw(Text(String(p.title.prefix(1))).font(.caption).foregroundColor(.white),at:point) }
                }
            }
            context.draw(Text("我").font(.caption.bold()).foregroundColor(LibraryPalette.pine),at:center)
        }.frame(height:260).accessibilityHidden(true)
    }
}

private struct CityPlot: View {
    let entries: [PersonalItem]
    var body: some View {
        let cities = entries.compactMap { PersonalCity.resolve($0.city) }
        let grouped = Dictionary(grouping: cities, by: \.name)
        return Canvas { context, size in
            let domestic = cities.allSatisfy { (73...135).contains($0.lng) && (18...54).contains($0.lat) }
            let bounds = domestic ? CGRect(x:72,y:17,width:65,height:38) : CGRect(x:-180,y:-60,width:360,height:137)
            func point(_ city: PersonalCity) -> CGPoint {
                let dx = (city.lng - bounds.minX)/bounds.width, dy = (bounds.maxY - city.lat)/bounds.height
                return CGPoint(x:18+dx*(size.width-36),y:18+dy*(size.height-36))
            }
            for city in PersonalCity.all where bounds.contains(CGPoint(x:city.lng,y:city.lat)) {
                let p = point(city)
                context.fill(Path(ellipseIn:CGRect(x:p.x-1.6,y:p.y-1.6,width:3.2,height:3.2)),with:.color(LibraryPalette.muted.opacity(0.24)))
            }
            var occupied = [CGRect]()
            for key in grouped.keys.sorted(by:{ (grouped[$0]?.count ?? 0) > (grouped[$1]?.count ?? 0) }) {
                guard let group = grouped[key], let city = group.first else { continue }
                let p = point(city)
                let r = min(13,4+sqrt(CGFloat(group.count)))
                context.fill(Path(ellipseIn:CGRect(x:p.x-r,y:p.y-r,width:2*r,height:2*r)),with:.color(LibraryPalette.pine))
                let target = CGPoint(x:min(size.width-44,max(44,p.x)),y:p.y>32 ? p.y-21 : p.y+21)
                let rect = CGRect(x:target.x-44,y:target.y-10,width:88,height:20)
                if !occupied.contains(where: { rect.intersects($0) }) {
                    context.draw(Text(key+" · \(group.count)").font(.caption.bold()).foregroundColor(LibraryPalette.ink),at:target)
                    occupied.append(rect)
                }
            }
        }.frame(height:232).background(LibraryPalette.panel,in:RoundedRectangle(cornerRadius:16)).accessibilityHidden(true)
    }
}
