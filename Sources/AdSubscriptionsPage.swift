import SwiftUI

/// 规则订阅页。
///
/// 单独成一个视图，是为了把「订阅更新进度」这类高频 `@Published` 变化的订阅范围限制在这一页里。
/// 之前挂在 `ContentView` 上，下载时每 64 KB 回调一次，整个浏览器视图树（含 `BrowserView.updateUIView`）
/// 都要跟着重算。这里自带 `@ObservedObject`，离开本页后进度更新不再影响任何其他界面。
struct AdSubscriptionsPage: View {
    @ObservedObject private var adStore = AdBlockStore.shared
    @ObservedObject private var adRuleEngine = AdRuleEngine.shared

    @AppStorage("adRulesAutoUpdate") private var adRulesAutoUpdate = "never"

    @State private var showingAddSubscription = false
    @State private var newSubscriptionName = ""
    @State private var newSubscriptionURL = ""
    @State private var subscriptionError: String?

    var body: some View {
        List {
            Section {
                Picker("自动更新", selection: $adRulesAutoUpdate) {
                    Text("从不").tag("never")
                    Text("每天").tag("daily")
                    Text("每周").tag("weekly")
                }
            }
            if adStore.isRefreshing || adRuleEngine.isCompiling {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(refreshHeadline)
                                .font(.subheadline)
                                .lineLimit(2)
                            Spacer(minLength: 8)
                            Text("\(Int((adStore.refreshFraction * 100).rounded()))%")
                                .font(.subheadline)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        if adStore.refreshPhase == .merging {
                            ProgressView()
                                .progressViewStyle(.linear)
                        } else {
                            ProgressView(value: adStore.refreshFraction)
                        }
                        if adRuleEngine.isCompiling {
                            Text("编译规则 \(adRuleEngine.compiledGroups)/\(adRuleEngine.totalGroups) 组（不影响浏览，编译完才接管子资源拦截）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("更新进度")
                }
            }
            Section {
                ForEach(adStore.subscriptions) { subscription in
                    Toggle(isOn: Binding(
                        get: { subscription.enabled },
                        set: { adStore.setEnabled($0, id: subscription.id) }
                    )) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(subscription.name)
                            Text(adStore.stateText(for: subscription))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button("删除", role: .destructive) {
                            adStore.removeSubscription(id: subscription.id)
                        }
                    }
                    .contextMenu {
                        Button("删除这个订阅", role: .destructive) {
                            adStore.removeSubscription(id: subscription.id)
                        }
                    }
                }
                Button("添加订阅") { showingAddSubscription = true }
            } header: {
                Text("规则订阅")
            } footer: {
                Text(adStore.status)
            }
        }
        .navigationTitle("规则订阅")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if adStore.isRefreshing {
                        adStore.cancelRefresh()
                    } else {
                        adStore.startRefresh()
                    }
                } label: {
                    Text(toolbarTitle)
                }
                // 合并是主线程上的同步计算，点取消也拦不住，干脆禁掉，别给假按钮。
                .disabled(isMerging)
            }
        }
        .alert("添加订阅", isPresented: $showingAddSubscription) {
            TextField("名称（可留空）", text: $newSubscriptionName)
            TextField("https://example.com/rules.txt", text: $newSubscriptionURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("添加") {
                if adStore.addSubscription(name: newSubscriptionName, url: newSubscriptionURL) {
                    newSubscriptionName = ""
                    newSubscriptionURL = ""
                } else {
                    subscriptionError = "订阅地址无效，需要 http(s) 链接。"
                }
            }
            Button("取消", role: .cancel) {
                newSubscriptionName = ""
                newSubscriptionURL = ""
            }
        }
        .alert(
            "添加失败",
            isPresented: Binding(
                get: { subscriptionError != nil },
                set: { if !$0 { subscriptionError = nil } }
            )
        ) {
            Button("好", role: .cancel) { subscriptionError = nil }
        } message: {
            Text(subscriptionError ?? "")
        }
    }

    /// 合并阶段：不能再启动、也取消不了，按钮显示「合并中…」并禁用。
    private var isMerging: Bool {
        adStore.isRefreshing && adStore.refreshPhase == .merging
    }

    /// 下载阶段给「取消」，合并阶段给「合并中…」，其余状态都是「更新」。
    private var toolbarTitle: String {
        guard adStore.isRefreshing else { return "更新" }
        return adStore.refreshPhase == .merging ? "合并中…" : "取消"
    }

    /// 顶部那一行：现在在下载第几个、叫什么，还是已经进到合并 / 编译阶段。
    private var refreshHeadline: String {
        if adRuleEngine.isCompiling, !adStore.isRefreshing {
            return "正在编译规则，浏览器已经可用"
        }
        switch adStore.refreshPhase {
        case .downloading:
            let index = min(adStore.refreshCompleted + 1, max(adStore.refreshTotal, 1))
            let name = adStore.refreshCurrentName.isEmpty ? "准备中" : adStore.refreshCurrentName
            return "下载 \(index)/\(max(adStore.refreshTotal, 1))：\(name)"
        case .merging:
            return "正在合并规则并解析域名…"
        case .finished:
            return "更新完成"
        case .idle:
            return "正在更新…"
        }
    }
}
