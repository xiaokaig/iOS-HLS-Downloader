import SwiftUI

/// 海报地址三种情况：绝对地址直接用；`//host/x.jpg` 补 https；`/upload/x.jpg` 这类相对路径
/// 要以站点根为基准——拿 api.php 当基准会多拼一截 /api.php/provide/vod/。
private func tvboxPosterURL(raw: String, site: TVBoxSite) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.hasPrefix("//") { return URL(string: "https:" + trimmed) }
    if let absolute = URL(string: trimmed), absolute.scheme != nil { return absolute }
    guard var components = URLComponents(string: site.api) else { return nil }
    components.path = "/"
    components.query = nil
    guard let root = components.url else { return nil }
    return URL(string: trimmed, relativeTo: root)?.absoluteURL
}

/// 聚合搜索的一行结果：同一部片子可能来自不同站点，详情要用它自己的站点去读线路。
struct TVBoxSearchHit: Identifiable {
    let site: TVBoxSite
    let video: TVBoxVideo
    var id: String { "\(site.id)#\(video.id)" }
}

struct TVBoxCatalogView: View {
    let site: TVBoxSite
    /// 聚合搜索要在同一份源里的所有站点之间搜，所以把整份站点表带进来。
    var allSites: [TVBoxSite] = []
    let onPlay: (TVBoxPlayback) -> Void

    @State private var keyword = ""
    @State private var searchResults: [TVBoxVideo] = []
    @State private var categories: [TVBoxCategory] = []
    @State private var catalogVideos: [TVBoxVideo] = []
    @State private var selectedCategoryID: String?
    /// 首次进页面才拉「全部」。从详情返回时 SwiftUI 会再跑一次 .task，
    /// 以前那样会把用户正在看的分类冲回「全部」。
    @State private var didInitialLoad = false
    @State private var isSearching = false
    @State private var isLoadingCatalog = false
    @State private var errorMessage: String?
    @State private var hasSearched = false
    @State private var page = 1
    @AppStorage("tvboxAggregateSearch") private var aggregateSearch = false
    @State private var aggregateHits: [TVBoxSearchHit] = []
    @State private var aggregateDone = 0
    @State private var aggregateTotal = 0
    @AppStorage("tvboxHideEmptyCategories") private var hideEmptyCategories = true
    @State private var emptyCategoryIDs: Set<String> = []
    @State private var probeDone = 0
    @State private var probeTotal = 0
    /// 正在跑的搜索；点“取消”要真的把它停掉，否则后台还在逐个站点请求，转圈停不下来。
    @State private var searchTask: Task<Void, Never>?
    /// 正在跑的片单请求：连点分类时把上一个掐掉，别让排队的老请求挡住新的。
    @State private var catalogTask: Task<Void, Never>?
    /// 每次片单请求的代号：连点分类时只认最后一次的结果。
    @State private var loadGeneration = 0

    private var visibleVideos: [TVBoxVideo] { hasSearched ? searchResults : catalogVideos }

    /// 普通搜索和片单只有一个站点，聚合搜索才需要在行里标出来源。
    private var visibleHits: [TVBoxSearchHit] {
        let hits: [TVBoxSearchHit]
        if hasSearched, aggregateSearch {
            hits = aggregateHits
        } else {
            hits = visibleVideos.map { TVBoxSearchHit(site: site, video: $0) }
        }
        // 采集站经常同一部片给两条相同 vod_id，ForEach 的 id 撞车会让 UICollectionView
        // 在 diff 时直接 abort（Invalid Number Of Items In Section）。这里按行 id 去掉重复。
        var seen = Set<String>()
        return hits.filter { seen.insert($0.id).inserted }
    }

    private var searchableSiteCount: Int {
        let unique = allSites.filter { ($0.type == 0 || $0.type == 1) && $0.searchable }
        return unique.isEmpty ? 0 : unique.count
    }

    private var displayCategories: [TVBoxCategory] {
        guard hideEmptyCategories else { return categories }
        return categories.filter { !emptyCategoryIDs.contains($0.id) }
    }

    private var hiddenCategoryCount: Int { categories.filter { emptyCategoryIDs.contains($0.id) }.count }

    var body: some View {
        List {
            Section("搜索") {
                HStack(spacing: 8) {
                    TextField("搜索影视名称", text: $keyword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { searchTask = Task { await search() } }
                    Button { searchTask = Task { await search() } } label: {
                        if isSearching { ProgressView() } else { Image(systemName: "magnifyingglass") }
                    }
                    .disabled(isSearching || keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if hasSearched {
                        Button("取消") {
                            searchTask?.cancel()
                            searchTask = nil
                            isSearching = false
                            hasSearched = false
                            searchResults = []
                            aggregateHits = []
                            aggregateDone = 0
                            aggregateTotal = 0
                            errorMessage = nil
                        }
                        .font(.caption)
                    }
                }
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up")
                    Text("聚合搜索")
                    if hasSearched, isSearching, aggregateTotal > 0 {
                        Text("\(min(aggregateDone, aggregateTotal))/\(aggregateTotal)")
                    } else if searchableSiteCount > 0 {
                        Text("\(searchableSiteCount) 个站点")
                    }
                    Spacer()
                    Toggle("聚合搜索", isOn: $aggregateSearch)
                        .labelsHidden()
                        .onChange(of: aggregateSearch) { isOn in
                            aggregateHits = []
                            if isOn, hasSearched {
                                hasSearched = false
                                searchResults = []
                            }
                        }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            if !hasSearched {
                Section("片单分类") {
                    if categories.isEmpty {
                        Text(isLoadingCatalog ? "正在读取分类…" : "该站点未提供分类，显示全部片单")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                categoryButton(title: "全部", id: nil)
                                ForEach(displayCategories) { category in
                                    categoryButton(title: category.name, id: category.id)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

                        HStack(spacing: 6) {
                            if probeTotal > 0 && probeDone < probeTotal {
                                ProgressView().controlSize(.mini)
                                Text("正在检查空分类 \(probeDone)/\(probeTotal)…")
                            } else if !hideEmptyCategories {
                                Image(systemName: "eye")
                                Text("显示全部 \(categories.count) 个分类")
                            } else if hiddenCategoryCount > 0 {
                                Image(systemName: "line.3.horizontal.decrease.circle")
                                Text("已隐藏 \(hiddenCategoryCount) 个空分类")
                            } else {
                                Image(systemName: "checkmark.circle")
                                Text("分类都有片单")
                            }
                            Spacer()
                            Toggle("隐藏空分类", isOn: $hideEmptyCategories)
                                .labelsHidden()
                                .onChange(of: hideEmptyCategories) { isOn in
                                    if isOn { Task { await probeEmptyCategories() } }
                                }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            if let errorMessage {
                Section("提示") {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                    if !hasSearched {
                        Button("重新加载片单") {
                            catalogTask?.cancel()
                            catalogTask = Task { await loadCatalog(categoryID: selectedCategoryID, page: 1) }
                        }
                    }
                }
            }

            Section(hasSearched ? "搜索结果" : "视频片单") {
                if (hasSearched && isSearching || !hasSearched && isLoadingCatalog) && visibleHits.isEmpty {
                    HStack { Spacer(); ProgressView(hasSearched ? "正在搜索…" : "正在加载片单…"); Spacer() }
                } else if visibleHits.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "film").font(.largeTitle).foregroundStyle(.tertiary)
                        Text(hasSearched ? "没有搜索结果" : "暂无片单")
                            .font(.headline)
                        Text(hasSearched
                             ? (aggregateSearch ? "已搜过 \(aggregateTotal) 个站点，换个关键词试试。" : "换一个关键词试试。")
                             : "可以切换分类，或使用上方搜索。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    ForEach(visibleHits) { hit in
                        NavigationLink {
                            TVBoxVideoDetailView(site: hit.site, video: hit.video, onPlay: onPlay)
                        } label: {
                            videoRow(hit.video, siteName: hasSearched && aggregateSearch ? hit.site.name : nil)
                        }
                    }
                    if !(hasSearched && aggregateSearch) {
                        HStack {
                            Button("上一页") {
                                if hasSearched { searchTask = Task { await search(page: max(1, page - 1)) } }
                                else { Task { await loadCatalog(categoryID: selectedCategoryID, page: max(1, page - 1)) } }
                            }
                            .buttonStyle(.borderless)
                            .disabled(page <= 1 || isSearching || isLoadingCatalog)
                            Spacer()
                            Text("第 \(page) 页").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("下一页") {
                                if hasSearched { searchTask = Task { await search(page: page + 1) } }
                                else { Task { await loadCatalog(categoryID: selectedCategoryID, page: page + 1) } }
                            }
                            .buttonStyle(.borderless)
                            .disabled(visibleVideos.count < 10 || isSearching || isLoadingCatalog)
                        }
                    }
                }
            }
        }
        .navigationTitle(site.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !didInitialLoad else { return }
            didInitialLoad = true
            await loadCatalog(categoryID: selectedCategoryID, page: 1)
            if let cached = TVBoxCategoryProbeCache.load(api: site.api) {
                emptyCategoryIDs = cached
            } else {
                // 空分类探测会连发几十个请求，晚一点再跑，别和用户第一次切分类抢连接。
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await probeEmptyCategories()
            }
        }
        .onChange(of: emptyCategoryIDs) { _ in
            reconcileSelectedCategoryIfHidden()
        }
    }

    /// 当前选中的分类被判空、chip 一起被隐藏后，列表不能停在一个已经看不见的分类上。
    /// 回落到「全部」并重拉一次片单，否则用户会以为卡住、或者不知道自己看的是哪一档。
    @MainActor
    private func reconcileSelectedCategoryIfHidden() {
        guard hideEmptyCategories, let current = selectedCategoryID else { return }
        guard !displayCategories.contains(where: { $0.id == current }) else { return }
        // 这一个分类已经拉出内容了，探测结果说它空多半是口径不同，别再把人踢回「全部」。
        guard catalogVideos.isEmpty else { return }
        selectedCategoryID = nil
        catalogTask?.cancel()
        catalogVideos = []
        isLoadingCatalog = true
        catalogTask = Task { await loadCatalog(categoryID: nil, page: 1) }
        AppDiagnostics.shared.log("TVBOX", "当前分类被判空并隐藏，回落到「全部」 api=\(site.api)")
    }

    /// 逐个分类拉第一页，明确返回 0 条才判定为空；请求失败一律不算空，宁可多显示不错删。
    @MainActor
    private func probeEmptyCategories() async {
        guard hideEmptyCategories, !categories.isEmpty, probeTotal == 0 else { return }
        let targets = Array(categories.prefix(60))
        probeTotal = targets.count
        probeDone = 0
        let found = await withTaskGroup(of: (String, Bool?).self) { group -> Set<String> in
            var found: Set<String> = []
            var done = 0
            var index = 0
            let limit = 4
            while index < min(limit, targets.count) {
                let id = targets[index].id
                group.addTask { (id, await TVBoxAPIClient.categoryIsEmpty(site: site, categoryID: id)) }
                index += 1
            }
            while let result = await group.next() {
                done += 1
                if let isEmpty = result.1, isEmpty { found.insert(result.0) }
                let snapshot = found
                let progress = done
                await MainActor.run {
                    emptyCategoryIDs = snapshot
                    probeDone = progress
                }
                if index < targets.count {
                    let id = targets[index].id
                    group.addTask { (id, await TVBoxAPIClient.categoryIsEmpty(site: site, categoryID: id)) }
                    index += 1
                }
            }
            return found
        }
        // 抽到的分类全被判空，多半是站点对探测请求的口径不同（比如 ac=list 不吃 t 参数），
        // 这时宁可全部保留，也不要把整个分类栏藏成空的。
        let reliable = (!targets.isEmpty && found.count >= targets.count) ? Set<String>() : found
        emptyCategoryIDs = reliable
        probeDone = 0
        probeTotal = 0
        TVBoxCategoryProbeCache.save(reliable, api: site.api)
    }

    private func categoryButton(title: String, id: String?) -> some View {
        Button {
            guard selectedCategoryID != id else { return }
            hasSearched = false
            searchResults = []
            selectedCategoryID = id
            // 立刻清空并显示加载态，别让旧列表停在那儿像没点动。
            catalogTask?.cancel()
            catalogVideos = []
            isLoadingCatalog = true
            catalogTask = Task { await loadCatalog(categoryID: id, page: 1) }
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(selectedCategoryID == id ? .white : .primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(selectedCategoryID == id ? Color.accentColor : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func videoRow(_ video: TVBoxVideo, siteName: String? = nil) -> some View {
        HStack(spacing: 12) {
            if let url = tvboxPosterURL(raw: video.imageURL, site: site) {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12))
                }
                .frame(width: 64, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.12))
                    .frame(width: 64, height: 88)
                    .overlay(Image(systemName: "film").foregroundStyle(.secondary))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(video.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                if !video.remarks.isEmpty {
                    Text(video.remarks).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let siteName {
                    Text(siteName).font(.caption2).foregroundStyle(.blue).lineLimit(1)
                } else {
                    Text("查看详情和选集").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    @MainActor
    private func search(page targetPage: Int = 1) async {
        let term = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, !isSearching else { return }
        if aggregateSearch {
            await aggregateSearchAll(term: term)
            return
        }
        isSearching = true
        errorMessage = nil
        hasSearched = true
        searchResults = []
        defer { isSearching = false }
        do {
            let videos = try await TVBoxAPIClient.search(site: site, keyword: term, page: targetPage)
            guard !Task.isCancelled else { return }
            searchResults = videos
            page = targetPage
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            errorMessage = "搜索失败：\(error.localizedDescription)"
        }
    }

    /// 并发搜这份源里所有能搜的站点：最多 6 个在飞，出一条追加一条。
    /// 同名影视按名字去重——同名换源意义不大，几十行一样的反而更难挑。
    @MainActor
    private func aggregateSearchAll(term: String) async {
        var targets: [TVBoxSite] = [site]
        for candidate in allSites where (candidate.type == 0 || candidate.type == 1) && candidate.searchable {
            if !targets.contains(where: { $0.api == candidate.api }) {
                targets.append(candidate)
            }
        }

        aggregateHits = []
        aggregateDone = 0
        aggregateTotal = targets.count
        hasSearched = true
        errorMessage = nil
        isSearching = true
        defer { isSearching = false }

        var seenNames: Set<String> = []
        let perSiteLimit = 20
        let totalLimit = 200

        await withTaskGroup(of: (TVBoxSite, [TVBoxVideo]).self) { group in
            var iterator = targets.makeIterator()
            var inflight = 0
            while inflight < 6, let next = iterator.next() {
                group.addTask {
                    let videos = (try? await TVBoxAPIClient.search(site: next, keyword: term, page: 1)) ?? []
                    return (next, videos)
                }
                inflight += 1
            }
            for await (target, videos) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                aggregateDone += 1
                for video in videos.prefix(perSiteLimit) where aggregateHits.count < totalLimit {
                    let key = video.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !key.isEmpty, seenNames.insert(key).inserted else { continue }
                    aggregateHits.append(TVBoxSearchHit(site: target, video: video))
                }
                if let next = iterator.next(), aggregateHits.count < totalLimit {
                    group.addTask {
                        let videos = (try? await TVBoxAPIClient.search(site: next, keyword: term, page: 1)) ?? []
                        return (next, videos)
                    }
                }
            }
        }
    }

    @MainActor
    private func loadCatalog(categoryID: String?, page targetPage: Int) async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoadingCatalog = true
        errorMessage = nil
        defer {
            if generation == loadGeneration { isLoadingCatalog = false }
        }
        let startedAt = Date()
        do {
            // 分类表只在还没有的时候取；切分类时再拉一遍分类，等于每次多跑一次全量列表。
            let result = try await TVBoxAPIClient.catalog(
                site: site,
                categoryID: categoryID,
                page: targetPage,
                includeCategories: categories.isEmpty
            )
            guard generation == loadGeneration else { return }
            let cost = String(format: "%.2f", Date().timeIntervalSince(startedAt))
            AppDiagnostics.shared.log(
                "TVBOX",
                "片单 分类=\(categoryID ?? "全部") 页=\(targetPage) 用时=\(cost)s 共\(result.videos.count)条 分类数=\(result.categories.count)"
            )
            if targetPage == 1 && categories.isEmpty { categories = result.categories }
            catalogVideos = result.videos
            page = targetPage
            selectedCategoryID = categoryID
        } catch {
            guard generation == loadGeneration else { return }
            errorMessage = "片单加载失败：\(error.localizedDescription)"
        }
    }
}

private enum TVBoxCategoryProbeCache {
    private static func key(_ api: String) -> String { "tvboxEmptyCategories.\(api)" }

    /// 返回 nil 表示没有可用缓存（需要重新探测）；空集合是有效结果。
    static func load(api: String) -> Set<String>? {
        guard let dict = UserDefaults.standard.dictionary(forKey: key(api)),
              let ids = dict["ids"] as? [String],
              let stamp = dict["date"] as? Double else { return nil }
        guard Date().timeIntervalSince1970 - stamp < 24 * 3600 else { return nil }
        return Set(ids)
    }

    static func save(_ ids: Set<String>, api: String) {
        UserDefaults.standard.set(["ids": Array(ids), "date": Date().timeIntervalSince1970], forKey: key(api))
    }
}

struct TVBoxVideoDetailView: View {
    let site: TVBoxSite
    let video: TVBoxVideo
    let onPlay: (TVBoxPlayback) -> Void

    @State private var detail: TVBoxVideoDetail?
    @State private var isLoading = false
    @State private var isStartingPlayback = false
    @State private var errorMessage: String?
    @State private var loadTask: Task<Void, Never>?
    @ObservedObject private var playbackHistory = TVBoxPlaybackHistory.shared

    /// 上次看的集：按 episode id 匹配，分享页被解析成 m3u8 后地址会变，用 id 才稳。
    private func watchedEntry(for source: TVBoxPlaySource) -> TVBoxPlaybackHistoryEntry? {
        let ids = Set(source.episodes.map(\.id))
        return playbackHistory.entries.first { ids.contains($0.playback.selectedEpisodeID) }
    }

    private static func clockText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        let minutes = total / 60
        let rest = total % 60
        return minutes > 0 ? "\(minutes):\(String(format: "%02d", rest))" : "\(rest) 秒"
    }

    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    if let url = posterImageURL {
                        AsyncImage(url: url) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12))
                        }
                        .frame(width: 78, height: 108)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.secondary.opacity(0.12))
                            .frame(width: 78, height: 108)
                            .overlay(Image(systemName: "film").foregroundStyle(.secondary))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(video.name).font(.headline)
                        if !video.remarks.isEmpty {
                            Text(video.remarks).font(.caption).foregroundStyle(.secondary)
                        }
                        if !displayedContent.isEmpty {
                            Text(displayedContent)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            if isLoading {
                Section("播放线路") {
                    HStack { ProgressView(); Text("正在读取线路和选集，请稍候…").font(.caption) }
                }
            }

            if let errorMessage {
                Section("状态") {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                    Button("重新读取线路") { startLoading() }
                }
            }

            if let detail, detail.playSources.isEmpty {
                Section("播放线路") {
                    Text("站点没有返回可识别的播放地址。部分站点需要 Spider 或专用解析器，当前版本暂不执行。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if let detail {
                ForEach(detail.playSources) { source in
                    Section(source.name) {
                        // 一集一行在长剧上要往下拖几十屏，改成自适应网格，一行放四五个。
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 8)], spacing: 8) {
                            let watched = watchedEntry(for: source)
                            ForEach(source.episodes) { episode in
                                let isWatched = watched?.playback.selectedEpisodeID == episode.id
                                Button {
                                    play(episode: episode, source: source, detail: detail)
                                } label: {
                                    VStack(spacing: 2) {
                                        Text(episode.name)
                                            .font(.subheadline.weight(isWatched ? .semibold : .medium))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.75)
                                            .foregroundStyle(isWatched ? Color.green : Color.primary)
                                        if let watched, isWatched {
                                            Text("上次看到 \(Self.clockText(watched.position))")
                                                .font(.system(size: 9))
                                                .lineLimit(1)
                                                .foregroundStyle(Color.green.opacity(0.9))
                                        }
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 38)
                                    .background(
                                        isWatched ? Color.green.opacity(0.18) : Color(uiColor: .secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 10)
                                    )
                                    .overlay {
                                        if isWatched {
                                            RoundedRectangle(cornerRadius: 10)
                                                .strokeBorder(Color.green.opacity(0.9), lineWidth: 2)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .disabled(isStartingPlayback)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .navigationTitle("影视详情")
        .navigationBarTitleDisplayMode(.inline)
        .task { startLoading() }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
    }

    private var posterImageURL: URL? {
        let detailPic = detail?.video.imageURL ?? ""
        let raw = detailPic.isEmpty ? video.imageURL : detailPic
        return tvboxPosterURL(raw: raw, site: site)
    }

    private var displayedContent: String {
        let raw = detail?.video.content.isEmpty == false ? detail!.video.content : video.content
        return Self.plainText(raw)
    }

    /// 采集站的简介基本是 HTML 片段（`<p>`、`<br/>`），塞进 Text 会把标签原样显示出来。
    /// 先把段落标签换成换行，再统一剥标签、解实体，最后压掉空行。
    private static func plainText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = raw
        for broken in ["</p>", "<br/>", "<br />", "<br>", "</div>"] {
            text = text.replacingOccurrences(of: broken, with: "\n", options: .caseInsensitive)
        }
        if let regex = try? NSRegularExpression(pattern: "<[^>]+>", options: []) {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..<text.endIndex, in: text),
                withTemplate: ""
            )
        }
        // &amp; 必须最后解，否则 `&amp;lt;` 会被二次解码成 `<`。
        let entities = [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"), ("&middot;", "·"), ("&amp;", "&")]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    private func play(episode: TVBoxEpisode, source: TVBoxPlaySource, detail: TVBoxVideoDetail) {
        guard !isStartingPlayback else { return }
        guard let url = URL(string: episode.url),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            errorMessage = TVBoxSourceError.noPlayableAddress.localizedDescription
            return
        }
        isStartingPlayback = true
        errorMessage = nil
        Task {
            // 有些站给的是分享页（HTML）而不是 m3u8，直接播会 403。
            // 先解析出真实播放地址，解析不出来就按原地址试一次。
            let resolved = await TVBoxPlaybackResolver.resolvePlayableURL(url) ?? url
            await MainActor.run {
                onPlay(TVBoxPlayback(
                    videoTitle: video.name,
                    sourceName: source.name,
                    episodeName: episode.name,
                    url: resolved,
                    playSources: detail.playSources,
                    selectedSourceID: source.id,
                    selectedEpisodeID: episode.id,
                    siteName: site.name,
                    siteID: site.id
                ))
                isStartingPlayback = false
            }
        }
    }

    @MainActor
    private func startLoading() {
        guard !isLoading else { return }
        loadTask?.cancel()
        isLoading = true
        errorMessage = nil
        detail = nil
        loadTask = Task {
            let started = Date()
            do {
                let result = try await TVBoxAPIClient.detail(site: site, video: video)
                guard !Task.isCancelled else { return }
                detail = result
                // Prewarm only the first episode on each route; avoid opening dozens of streams at once.
                for source in result.playSources.prefix(4) {
                    if let firstEpisode = source.episodes.first,
                       let url = URL(string: firstEpisode.url),
                       TVBoxPlaybackResolver.looksPlayable(url) {
                        TVBoxPlaybackPreloader.shared.preload(url)
                    }
                }
                AppDiagnostics.shared.log("TVBOX", "详情加载完成 site=\(site.name) video=\(video.name) routes=\(result.playSources.count) seconds=\(String(format: "%.1f", Date().timeIntervalSince(started)))")
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = "线路读取失败：\(error.localizedDescription)"
                AppDiagnostics.shared.log("TVBOX", "详情加载失败 video=\(video.name) error=\(error.localizedDescription)")
            }
            if !Task.isCancelled { isLoading = false }
        }
    }
}
