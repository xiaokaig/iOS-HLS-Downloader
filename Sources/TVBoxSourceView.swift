import SwiftUI

private struct TVBoxSourceHistoryEntry: Codable, Identifiable {
    let id: String
    let url: String
    let title: String
    let lastUsed: Date
}

struct TVBoxSourceView: View {
    let downloadQueue: DownloadQueueManager
    let onOpenDownloads: () -> Void
    let onOpenFiles: () -> Void
    @AppStorage("tvboxSourceHistory") private var sourceHistoryJSON = "[]"
    @AppStorage("tvboxCurrentSourceAddress") private var sourceAddress = ""
    @AppStorage("tvboxParsedSourceCache") private var parsedSourceCacheJSON = ""
    /// 置顶站点的 api 地址，按置顶顺序存。
    @AppStorage("tvboxPinnedSiteAPIs") private var pinnedSitesJSON = "[]"
    @State private var activePlayback: TVBoxPlayback?
    @State private var activeResumePosition = 0.0
    @State private var parsedSource: TVBoxParsedSource?
    @State private var isLoading = false
    @State private var statusMessage = "首次使用请粘贴 TVBox JSON 源地址。"
    @State private var sourceHost = ""
    @ObservedObject private var playbackHistory = TVBoxPlaybackHistory.shared

    private var sourceHistory: [TVBoxSourceHistoryEntry] {
        guard let data = sourceHistoryJSON.data(using: .utf8) else { return [] }
        let decoder = JSONDecoder()
        guard let entries = try? decoder.decode([TVBoxSourceHistoryEntry].self, from: data) else { return [] }
        let sortedEntries = entries.sorted { first, second in
            first.lastUsed > second.lastUsed
        }
        return sortedEntries
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Button(action: onOpenDownloads) {
                        Label("下载管理", systemImage: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    Button(action: onOpenFiles) {
                        Label("已下载", systemImage: "folder.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }

                VStack(alignment: .leading, spacing: 13) {
                    Label("当前影视源", systemImage: "dot.radiowaves.left.and.right")
                        .font(.headline)

                    Text("源地址")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .center, spacing: 8) {
                        TextField("粘贴 TVBox JSON 源地址", text: $sourceAddress, axis: .vertical)
                            .font(.system(.subheadline, design: .rounded))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...4)
                        Menu {
                            if sourceHistory.isEmpty {
                                Text("暂无源历史")
                            } else {
                                Section("历史源") {
                                    // 一个源只占一条，展开后才是「填入 / 删除」，
                                    // 免得同一串地址在上面选一次、在下面又删一次。
                                    ForEach(sourceHistory) { entry in
                                        Menu {
                                            Button {
                                                sourceAddress = entry.url
                                                statusMessage = "已填入历史源地址；点击读取按钮才会切换。"
                                            } label: {
                                                Label("填入这个源", systemImage: "arrow.right.circle")
                                            }
                                            Button(role: .destructive) {
                                                removeHistoryEntry(entry.id)
                                            } label: {
                                                Label("删除", systemImage: "trash")
                                            }
                                        } label: {
                                            // Menu 里只会渲染一行，光写域名的话同域名下几个源长得一模一样。
                                            Text(historyLabel(entry))
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 42, height: 42)
                                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .accessibilityLabel("历史影视源")
                    }

                    if !sourceAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "link").font(.caption2)
                            Text(addressSummary(sourceAddress))
                                .font(.caption2)
                                .truncationMode(.middle)
                                .lineLimit(1)
                            Spacer()
                        }
                        .foregroundStyle(.secondary)
                    }

                    Button {
                        Task { await importSource() }
                    } label: {
                        HStack {
                            Spacer()
                            if isLoading { ProgressView().tint(.white) }
                            Label(isLoading ? "正在读取影视源…" : "读取并切换源", systemImage: "arrow.triangle.2.circlepath")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                        .padding(.vertical, 13)
                        .foregroundStyle(.white)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .disabled(isLoading || sourceAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.primary.opacity(0.06), lineWidth: 1))

                HStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.timemachine")
                        .font(.title2).foregroundStyle(Color.accentColor)
                        .frame(width: 42, height: 42)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("解析缓存").font(.subheadline.weight(.semibold))
                        Text(parsedSourceCacheJSON.isEmpty ? "暂无已保存的影视源解析缓存" : "已缓存当前影视源，可在此清理")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !parsedSourceCacheJSON.isEmpty {
                        Button("清理", role: .destructive) {
                            parsedSourceCacheJSON = ""
                            parsedSource = nil
                            sourceHost = ""
                            statusMessage = "解析缓存已清理；源地址和源历史保留。"
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                }
                .padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))

                NavigationLink {
                    TVBoxPlaybackHistoryView { playback, position in
                        activePlayback = playback
                        activeResumePosition = position
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "play.rectangle.on.rectangle")
                            .font(.title2).foregroundStyle(Color.accentColor)
                            .frame(width: 42, height: 42)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 3) {
                            Text("播放历史").font(.subheadline.weight(.semibold))
                            Text("继续上次观看的位置").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(currentSourceHistoryCount)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(14)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                }
                .buttonStyle(.plain)

                if let parsedSource {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(parsedSource.title).font(.title3.weight(.bold))
                            Spacer()
                            Text("已加载").font(.caption.weight(.semibold)).foregroundStyle(.green)
                        }
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                            sourceMetric("站点", value: "\(parsedSource.siteCount)")
                            sourceMetric("解析器", value: "\(parsedSource.parseCount)")
                            sourceMetric("直播", value: "\(parsedSource.liveCount)")
                        }
                        if !sourceHost.isEmpty {
                            Label(sourceHost, systemImage: "server.rack")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let spider = parsedSource.spiderReference, !spider.isEmpty {
                            Text("Spider：\(spider)").font(.caption).foregroundStyle(.secondary)
                        }
                        Text("标准 XML/JSON CMS 支持分类片单、搜索、详情和直链播放。Spider、扩展 API、直播及解析器暂不执行，已自动排在列表末尾。")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("站点列表").font(.headline)
                            Spacer()
                            Text("\(supportedSites.count) 个可用").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(supportedSites) { site in
                            NavigationLink {
                                TVBoxCatalogView(site: site, allSites: supportedSites, onPlay: { playback in
                                    activeResumePosition = 0
                                    activePlayback = playback
                                    TVBoxPlaybackHistory.shared.record(playback, position: 0, duration: 0, sourceAddress: sourceAddress)
                                })
                            } label: {
                                siteRow(site, enabled: true)
                                    .padding(12)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(pinnedSiteAPIs.contains(site.api) ? "取消置顶" : "置顶这个源") {
                                    togglePin(site)
                                }
                            }
                        }
                        if !unsupportedSites.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "nosign").font(.caption2)
                                Text("暂不支持 \(unsupportedSites.count) 个站点（Spider / 扩展 API / 不可搜索），已置底")
                                    .font(.caption2)
                                Spacer()
                            }
                            .foregroundStyle(.secondary)
                            .padding(.top, 6)
                            ForEach(unsupportedSites) { site in
                                siteRow(site, enabled: false)
                                    .padding(12)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                                    .opacity(0.72)
                            }
                        }
                    }
                }
                BuildIdentityBadge()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("TVBox 影视源")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if sourceAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let lastUsed = sourceHistory.first {
                sourceAddress = lastUsed.url
            }
            if parsedSource == nil, !parsedSourceCacheJSON.isEmpty,
               let data = parsedSourceCacheJSON.data(using: .utf8),
               let cached = try? JSONDecoder().decode(TVBoxParsedSource.self, from: data) {
                parsedSource = cached
                sourceHost = URL(string: sourceAddress)?.host ?? ""
                statusMessage = "已自动恢复上次影视源：\(cached.title)（\(cached.siteCount) 个站点）。"
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { activePlayback != nil },
            set: { if !$0 { activePlayback = nil } }
        )) {
            if let playback = activePlayback {
                HLSPlayerScreen(
                    url: playback.url,
                    title: playback.videoTitle,
                    subtitle: "\(playback.sourceName) · \(playback.episodeName)",
                    preloadedAsset: TVBoxPlaybackPreloader.shared.asset(for: playback.url),
                    tvboxPlayback: playback,
                    downloadQueue: downloadQueue,
                    resumePosition: activeResumePosition,
                    onPlaybackProgress: { item, position, duration in
                        TVBoxPlaybackHistory.shared.record(item, position: position, duration: duration, sourceAddress: sourceAddress)
                    },
                    onClose: { activePlayback = nil; activeResumePosition = 0 }
                )
                .background(.black)
            }
        }
    }

    /// 当前影视源下的历史条数：换源之后不再把上一个源的记录算进来。
    private var currentSourceHistoryCount: Int {
        var current = sourceAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        while current.hasSuffix("/") { current.removeLast() }
        guard !current.isEmpty else { return playbackHistory.entries.count }
        return playbackHistory.entries.filter { entry in
            guard var address = entry.sourceAddress else { return false }
            address = address.trimmingCharacters(in: .whitespacesAndNewlines)
            while address.hasSuffix("/") { address.removeLast() }
            return address.caseInsensitiveCompare(current) == .orderedSame
        }.count
    }

    private var pinnedSiteAPIs: [String] {
        (try? JSONDecoder().decode([String].self, from: Data(pinnedSitesJSON.utf8))) ?? []
    }

    private func togglePin(_ site: TVBoxSite) {
        var list = pinnedSiteAPIs
        if let index = list.firstIndex(of: site.api) {
            list.remove(at: index)
        } else {
            list.insert(site.api, at: 0)
        }
        if let data = try? JSONEncoder().encode(list),
           let text = String(data: data, encoding: .utf8) {
            pinnedSitesJSON = text
        }
    }

    private var supportedSites: [TVBoxSite] {
        let supported = (parsedSource?.sites ?? []).filter(isSupportedSite)
        let pinned = pinnedSiteAPIs
        guard !pinned.isEmpty else { return supported }
        let rank = Dictionary(uniqueKeysWithValues: pinned.enumerated().map { ($1, $0) })
        // 置顶的按置顶顺序在前，其余保持源里的原始顺序（1_000_000 + 原下标，避免不稳定排序打乱）。
        return supported.enumerated()
            .sorted { lhs, rhs in
                let left = rank[lhs.element.api] ?? (1_000_000 + lhs.offset)
                let right = rank[rhs.element.api] ?? (1_000_000 + rhs.offset)
                return left < right
            }
            .map(\.element)
    }

    private var unsupportedSites: [TVBoxSite] {
        (parsedSource?.sites ?? []).filter { !isSupportedSite($0) }
    }

    private func isSupportedSite(_ site: TVBoxSite) -> Bool {
        (site.type == 0 || site.type == 1) && site.searchable
    }

    private func sourceMetric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title3.weight(.bold).monospacedDigit())
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func siteRow(_ site: TVBoxSite, enabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(site.name).font(.subheadline.weight(.semibold))
                if pinnedSiteAPIs.contains(site.api) {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Text(site.typeName)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
            }
            if !site.api.isEmpty {
                Text(site.api).font(.caption2).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(2)
            }
            Text(enabled ? "浏览分类片单、搜索影视和查看详情" : site.compatibilityDescription)
                .font(.caption).foregroundStyle(enabled ? Color.secondary : Color.orange)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    @MainActor
    private func importSource(address: String? = nil) async {
        let rawAddress = (address ?? sourceAddress).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawAddress.isEmpty, !isLoading else { return }
        isLoading = true
        statusMessage = "正在下载并检查影视源…"
        defer { isLoading = false }
        do {
            let (source, finalURL) = try await TVBoxSourceParser.fetch(rawAddress)
            parsedSource = source
            sourceHost = finalURL.host ?? ""
            sourceAddress = rawAddress
            if let data = try? JSONEncoder().encode(source), let cached = String(data: data, encoding: .utf8) {
                parsedSourceCacheJSON = cached
            }
            saveHistory(url: rawAddress, title: source.title)
            statusMessage = "读取成功：\(source.siteCount) 个站点，已加入源历史。"
        } catch {
            statusMessage = "读取失败：\(error.localizedDescription)"
        }
    }

    /// 同域名下常有多个源（clun.top 下面既有 fun.json 也有 box.json），
    /// 历史菜单只渲染一行，所以把路径最后一段拼进标题，光看域名是分不出哪个是哪个的。
    private func historyLabel(_ entry: TVBoxSourceHistoryEntry) -> String {
        let raw = entry.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw) else { return raw }
        let host = url.host ?? entry.title
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty else {
            if let query = url.query, !query.isEmpty { return host + "?" + query }
            return host
        }
        let tail = path.split(separator: "/").last.map(String.init) ?? path
        return "\(host)/\(tail)"
    }

    private func addressSummary(_ raw: String) -> String {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return raw }
        var text = url.host ?? raw
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !path.isEmpty {
            text += "/" + path
        } else if let query = url.query, !query.isEmpty {
            text += "?" + query
        }
        return text
    }

    private func saveHistory(url: String, title: String) {
        var entries = sourceHistory.filter { $0.url != url }
        entries.insert(TVBoxSourceHistoryEntry(id: UUID().uuidString, url: url, title: title, lastUsed: Date()), at: 0)
        entries = Array(entries.prefix(30))
        if let data = try? JSONEncoder().encode(entries), let value = String(data: data, encoding: .utf8) {
            sourceHistoryJSON = value
        }
    }

    private func removeHistoryEntry(_ id: String) {
        let entries = sourceHistory.filter { $0.id != id }
        if let data = try? JSONEncoder().encode(entries), let value = String(data: data, encoding: .utf8) {
            sourceHistoryJSON = value
        }
    }
}
