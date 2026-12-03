import SwiftUI

/// 书源管理：导入、启用、检测、删除、排序。导入支持粘贴 JSON 或书源订阅地址。
struct BookSourceListView: View {
    @ObservedObject private var store = BookSourceStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showingImport = false
    @State private var importText = ""
    @State private var importing = false
    @State private var importMessage: String?
    @State private var checkingID: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.sources.isEmpty {
                        Text("还没有书源。点右上角「+」粘贴阅读 3.0 的书源 JSON，或填入订阅地址。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.sources) { source in
                        sourceRow(source)
                    }
                    .onDelete { offsets in
                        offsets.map { store.sources[$0].id }.forEach(store.remove)
                    }
                    .onMove { offsets, destination in
                        store.move(from: offsets, to: destination)
                    }
                } header: {
                    Text("书源（\(store.enabledSources.count)/\(store.sources.count) 已启用）")
                }
            }
            .navigationTitle("书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        EditButton()
                        Button {
                            importText = ""
                            importMessage = nil
                            showingImport = true
                        } label: {
                            Image(systemName: "plus")
                        }
                    }
                }
            }
            .sheet(isPresented: $showingImport) { importSheet }
        }
    }

    private func sourceRow(_ source: BookSource) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(source.name).font(.subheadline.weight(.medium))
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { source.enabled },
                    set: { store.setEnabled(id: source.id, enabled: $0) }
                ))
                .labelsHidden()
            }
            HStack(spacing: 6) {
                Text(source.host).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if !source.group.isEmpty {
                    Text(source.group).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            HStack(spacing: 10) {
                Button {
                    check(source)
                } label: {
                    HStack(spacing: 4) {
                        if checkingID == source.id {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "bolt.horizontal.circle")
                        }
                        Text("检测").font(.caption2)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(checkingID != nil)
                if let ok = source.lastCheckOK {
                    Label(ok ? "可用" : "失败", systemImage: ok ? "checkmark.circle" : "xmark.circle")
                        .font(.caption2)
                        .foregroundStyle(ok ? .green : .red)
                    if let message = source.lastCheckMessage, !message.isEmpty {
                        Text(message).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var importSheet: some View {
        NavigationStack {
            List {
                Section {
                    TextEditor(text: $importText)
                        .font(.caption.monospaced())
                        .frame(minHeight: 200)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("粘贴书源 JSON 或订阅地址")
                } footer: {
                    if let importMessage {
                        Text(importMessage).foregroundStyle(.secondary)
                    } else {
                        Text("支持阅读 3.0 导出的 JSON 数组；填 http 地址则直接下载后导入。")
                    }
                }
                Section {
                    Button("从剪贴板粘贴") {
                        importText = UIPasteboard.general.string ?? ""
                    }
                }
            }
            .navigationTitle("导入书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { showingImport = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await runImport() }
                    } label: {
                        if importing { ProgressView().controlSize(.small) } else { Text("导入") }
                    }
                    .disabled(importing || importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func runImport() async {
        importing = true
        importMessage = nil
        do {
            let result = try await store.importText(importText)
            importMessage = "导入完成：新增 \(result.added) 条，更新 \(result.updated) 条"
            AppDiagnostics.shared.log("READER", "导入书源 新增\(result.added) 更新\(result.updated)")
            if result.added + result.updated > 0 {
                showingImport = false
            }
        } catch {
            importMessage = error.localizedDescription
            AppDiagnostics.shared.log("READER", "导入书源失败 \(error.localizedDescription)")
        }
        importing = false
    }

    private func check(_ source: BookSource) {
        checkingID = source.id
        Task {
            // 用一条常见关键词跑一次搜索，能出结果才算真能用。
            do {
                let results = try await BookSourceService.search(keyword: "剑", source: source)
                store.updateCheck(id: source.id, ok: !results.isEmpty, message: results.isEmpty ? "搜索无结果" : "\(results.count) 条")
                AppDiagnostics.shared.log("READER", "书源检测 \(source.name) 结果\(results.count)")
            } catch {
                store.updateCheck(id: source.id, ok: false, message: error.localizedDescription)
                AppDiagnostics.shared.log("READER", "书源检测失败 \(source.name) \(error.localizedDescription)")
            }
            checkingID = nil
        }
    }
}
