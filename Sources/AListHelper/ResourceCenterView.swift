import SwiftUI

/// 资源中心窗口：⚠️ 现在只剩「设置」为主入口。
///
/// 搜索已经挪进内核窗口首页（`KernelSearchBarView`），这个窗口负责：
///   - 设置：夸克扫码登录、资源站管理、转存目录
///   - 追更：追剧列表与巡检开关
///   - 推荐：豆瓣热门，点一下丢回内核搜索框
struct ResourceCenterView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case settings = "设置"
        case watch = "追更"
        case hot = "推荐"
        var id: String { rawValue }

        var icon: String {
            switch self {
            case .settings: return "gearshape"
            case .watch: return "arrow.triangle.2.circlepath"
            case .hot: return "flame"
            }
        }
    }

    let onClose: () -> Void

    @StateObject private var center = ResourceCenter.shared
    @State private var tab: Tab

    init(initialTab: Tab = .settings, onClose: @escaping () -> Void) {
        self.onClose = onClose
        _tab = State(initialValue: initialTab)
    }

    /// 窗口已存在时，由外部请求切到某一页。
    static func requestTab(_ t: Tab) {
        NotificationCenter.default.post(name: .rcSwitchTab, object: t.rawValue)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: 900, minHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: .rcSwitchTab)) { note in
            guard let raw = note.object as? String, let t = Tab(rawValue: raw) else { return }
            tab = t
        }
        .onReceive(NotificationCenter.default.publisher(for: ResourceCenter.openSettingsNote)) { _ in
            tab = .settings
        }
        .onReceive(NotificationCenter.default.publisher(for: .resourceSearchRequested)) { note in
            // 从推荐页点卡片：回到内核窗口的搜索框去搜。
            // 内核进程收到这条通知后自己把关键词填进搜索条并发起搜索。
            guard let kw = note.object as? String, !kw.isEmpty else { return }
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("com.local.AListHelper.searchKeyword"),
                object: kw, userInfo: nil, deliverImmediately: true
            )
            onClose()
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle.magnifyingglass")
                    .font(.title3)
                Text("资源中心")
                    .font(.headline)
                Text(AppVersion.mode.label)
                    .font(.system(size: 10))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .foregroundStyle(.secondary)
            }

            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { t in
                    Label(t.rawValue, systemImage: t.icon).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 300)

            Spacer()

            quarkBadge

            Button("关闭") { onClose() }
                .keyboardShortcut(.escape)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var quarkBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(center.isQuarkConnected ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(center.isQuarkConnected
                 ? "夸克已连接" + (center.quarkUid.isEmpty ? "" : "（\(center.quarkUid.prefix(8))…）")
                 : "夸克未连接")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.secondary.opacity(0.1)))
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .settings:
            ResourceSettingsView()
        case .hot:
            HotTabView()
        case .watch:
            WatchTabView()
        }
    }
}

extension Notification.Name {
    /// 资源中心窗口切页
    static let rcSwitchTab = Notification.Name("rc.switchTab")
}
