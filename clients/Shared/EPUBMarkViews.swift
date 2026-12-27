import SwiftUI
import LibraryCore

struct EPUBMarkEditor: View {
    let original: EPUBMark?
    let save: (EPUBMark?, EPUBMark?) throws -> Void
    @State private var mark: EPUBMark
    @State private var confirmingDelete = false
    @State private var error: String?
    @FocusState private var writing: Bool
    @Environment(\.dismiss) private var dismiss

    init(mark: EPUBMark, isNew: Bool, save: @escaping (EPUBMark?, EPUBMark?) throws -> Void) {
        original = isNew ? nil : mark
        _mark = State(initialValue: mark)
        self.save = save
    }

    private var title: String { original == nil ? "添加批注" : "编辑高亮与批注" }

    private var saveButton: some View {
        Button("保存") { commit(mark) }
            .disabled(original == nil && mark.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @ViewBuilder private var deleteButton: some View {
        if let original {
            Button(role: .destructive) { confirmingDelete = true } label: {
                Label(original.comment.isEmpty ? "删除高亮" : "删除高亮和批注", systemImage: "trash")
            }
            .confirmationDialog("删除这条标记？", isPresented: $confirmingDelete) {
                Button("删除", role: .destructive) { commit(nil) }
            }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                #if os(macOS)
                Text(title).font(.title3.bold())
                #endif
                HStack(spacing: 12) {
                    Capsule().fill(mark.color.tint).frame(width: 4)
                    Text(mark.quote).font(.body).lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)
                }.fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text("高亮颜色").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    ForEach(EPUBMark.Color.allCases, id: \.self) { color in
                        Button {
                            mark.color = color
                        } label: {
                            Circle().fill(color.tint).frame(width: 27, height: 27)
                                .overlay {
                                    if mark.color == color {
                                        Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.black)
                                    }
                                }
                                .frame(width: 40, height: 40).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(color.title).help(color.title)
                            .accessibilityAddTraits(color == mark.color ? .isSelected : [])
                    }
                }
                TextEditor(text: $mark.comment)
                    .focused($writing)
                    .font(.body)
                    .accessibilityLabel("批注内容")
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 90)
                    .background(.background, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.15)))
                    .overlay(alignment: .topLeading) {
                        if mark.comment.isEmpty {
                            Text("写下你的想法…").foregroundStyle(.secondary).padding(13).allowsHitTesting(false)
                        }
                    }
                if let error { Text(error).foregroundStyle(.red).font(.callout) }
                #if os(macOS)
                HStack(spacing: 12) {
                    deleteButton.buttonStyle(.borderless).foregroundStyle(.red)
                    Spacer()
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    saveButton.keyboardShortcut(.defaultAction)
                }
                #else
                deleteButton
                #endif
            }
            .padding(20)
            #if os(iOS)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { saveButton }
            }
            #endif
        }
        .foregroundStyle(.primary).tint(LibraryPalette.pine)
        .task { writing = original == nil }
        .interactiveDismissDisabled(mark != original && (original != nil || !mark.comment.isEmpty))
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 360, idealHeight: 400)
        #endif
    }

    private func commit(_ next: EPUBMark?) {
        do {
            try save(original, next)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct EPUBMarkList: View {
    let marks: [EPUBMark]
    let sections: [EPUBSection]
    let fileHash: String
    let jump: (EPUBMark) -> Void
    let save: (EPUBMark?, EPUBMark?) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editing: EPUBMark?
    @State private var query = ""

    private var matches: [EPUBMark] {
        marks.reversed().filter {
            query.isEmpty || $0.quote.localizedStandardContains(query) || $0.comment.localizedStandardContains(query)
        }
    }

    var body: some View {
        let results = matches
        NavigationStack {
            VStack(spacing: 0) {
                #if os(macOS)
                VStack(spacing: 16) {
                    HStack {
                        Text("高亮与批注").font(.title3.bold())
                        Text("\(marks.count)").foregroundStyle(.secondary).monospacedDigit()
                        Spacer()
                        Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                    }
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索原文或批注", text: $query).textFieldStyle(.plain)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel("清空搜索")
                        }
                    }.padding(8).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }.padding(18)
                Divider()
                #endif
                List(results) { mark in row(mark) }
                    .overlay {
                        if marks.isEmpty {
                            ContentUnavailableView("还没有高亮和批注", systemImage: "highlighter",
                                                   description: Text("选中书中的文字，即可高亮或添加批注。"))
                        } else if results.isEmpty {
                            ContentUnavailableView.search(text: query)
                        }
                    }
            }
            #if os(iOS)
            .searchable(text: $query, prompt: "搜索原文或批注")
            .navigationTitle("高亮与批注")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            #endif
            .sheet(item: $editing) { mark in
                EPUBMarkEditor(mark: mark, isNew: false, save: save)
            }
        }
        .foregroundStyle(.primary).tint(LibraryPalette.pine)
        #if os(macOS)
        .frame(minWidth: 430, idealWidth: 520, minHeight: 460, idealHeight: 560)
        #endif
    }

    private func row(_ mark: EPUBMark) -> some View {
        let section = sections.first { $0.path == mark.location.path }
        let detached = mark.fileHash != fileHash || section == nil
        return HStack(alignment: .top, spacing: 10) {
            Button { jump(mark) } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Circle().fill(mark.color.tint).frame(width: 10, height: 10)
                        Text(detached ? "原件已变化，位置待核对" : section?.title ?? "")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(mark.quote).lineLimit(3)
                    if !mark.comment.isEmpty {
                        Label(mark.comment, systemImage: "text.bubble")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(detached).help("回到原文")
            Button { editing = mark } label: {
                Image(systemName: "ellipsis.circle").frame(width: 36, height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("编辑或删除").help("编辑或删除")
        }.padding(.vertical, 6)
    }
}
