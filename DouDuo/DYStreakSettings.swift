import SwiftUI

/// 「更多 → 设置 → 私信 → 自动续火花」
/// 界面只留三样：一个开关、一个目标会话、「立即续一次」。判断和重试全在 `DYStreakKeeper` 里。
struct DYStreakSettingsScreen: View {
    @StateObject private var keeper = DYStreakKeeper.shared
    @State private var busy = false

    var body: some View {
        List {
            Section {
                DDSettingRow(icon: "flame.fill", tint: DDSettingTint.orange, title: "每日自动续火花",
                             subtitle: "对准的会话每天一条，启动和回前台补做") {
                    Toggle("每日自动续火花", isOn: Binding(get: { keeper.enabled },
                                                       set: { keeper.setEnabled($0) }))
                        .labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.streak.enabled")
                }
                TextField("要发的内容", text: $keeper.text)
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("settings.streak.text")
            } header: { Text("自动续火花") } footer: {
                Text("选中的多个会话都生效。成功以「服务端回执 + 对方可见」为准，没确认就不算成功；"
                     + "失败按 30 秒 / 2 分钟 / 10 分钟退避重试。自动发消息属于平台不鼓励的行为，请自己把握频率。")
            }

            Section {
                NavigationLink {
                    DYStreakTargetsScreen()
                } label: {
                    DDSettingRow(icon: "person.fill", tint: DDSettingTint.green, title: "目标会话",
                                 subtitle: "已选 \(keeper.targets.count) 个") {
                        EmptyView()
                    }
                }
                .accessibilityIdentifier("settings.streak.target")
            } header: { Text("目标") }

            Section {
                Button {
                    guard !busy else { return }
                    busy = true
                    Task {
                        await keeper.runNow()
                        busy = false
                    }
                } label: {
                    HStack {
                        Text("立即续一次").foregroundStyle(.primary)
                        Spacer()
                        if busy { ProgressView() }
                    }
                }
                .disabled(busy || keeper.targets.isEmpty)
                .accessibilityIdentifier("settings.streak.run")
            } footer: {
                if let r = keeper.lastResult { Text(r) }
            }
        }
        .navigationTitle("自动续火花")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 选多个要续火花的会话。列表直接读私信接口（不用先打开「信息」页），读不到再退本地缓存。
struct DYStreakTargetsScreen: View {
    @StateObject private var keeper = DYStreakKeeper.shared
    @State private var loading = false
    @State private var query = ""

    private var rows: [DYStreakTarget] {
        let all = keeper.choices
        let filtered = query.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(query) }
        // 已选中的排最前，便于确认
        return filtered.filter { keeper.isSelected($0.id) } + filtered.filter { !keeper.isSelected($0.id) }
    }

    var body: some View {
        List {
            Section {
                if rows.isEmpty {
                    Button {
                        reload()
                    } label: {
                        HStack {
                            Text(loading ? "正在读取会话…" : "重新读取会话列表")
                            Spacer()
                            if loading { ProgressView() }
                        }
                    }
                    .disabled(loading)
                }
                ForEach(rows) { row in
                    Button {
                        keeper.select(row)
                    } label: {
                        HStack(spacing: 12) {
                            Text(row.name).font(.body).lineLimit(1)
                            Spacer(minLength: 8)
                            Image(systemName: keeper.isSelected(row.id) ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(keeper.isSelected(row.id) ? Color(uiColor: .systemGreen) : Color.secondary.opacity(0.4))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.streak.row.\(row.id.suffix(6))")
                }
            } footer: {
                Text("多选：点同一个取消，点别的加入。支持单聊和群聊；对方还没回过消息的陌生人单聊不发。")
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索会话")
        .navigationTitle("目标会话")
        .navigationBarTitleDisplayMode(.inline)
        .task { reload() }
    }

    private func reload() {
        guard !loading else { return }
        loading = true
        Task {
            await keeper.loadChoices()
            loading = false
        }
    }
}