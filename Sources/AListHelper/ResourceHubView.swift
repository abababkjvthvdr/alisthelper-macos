import SwiftUI
import AppKit
import Combine
import CoreGraphics

/// 资源中心主窗口的根视图。
///
/// 全部界面都在「外壳进程」的同一个 NSWindow 里，侧边栏切换页面：
///   搜索（搜剧 → 选海报 → 获取到网盘） / 追更 / 推荐 / 设置
///
/// 为什么不做成独立的小窗口：搜索结果需要点按钮（获取、复制链接、扫码登录），
/// 而外壳进程不激活 App 时弹出来的浮层窗口收不到 SwiftUI 的点击，
/// 激活 App 又会被内核窗口抢回去。做成一个真正的前台窗口就没有这个问题。
///
/// 窗口第一次显示时会自动跑一遍搜索（关键词来自内核首页的搜索条）。
struct ResourceHubView: View {
    enum Page: String, CaseIterable, Identifiable {
        case search = "搜索"
        case manualSeries = "剧集链接"
        case manualMovies = "电影链接"
        case watch = "已保存链接"
        case hot = "推荐"
        case settings = "设置"
        var id: String { rawValue }

        var icon: String {
            switch self {
            case .search: return "magnifyingglass"
            case .manualSeries: return "tv"
            case .manualMovies: return "film"
            case .watch: return "link"
            case .hot: return "flame"
            case .settings: return "gearshape"
            }
        }
    }

    @ObservedObject var state: ResourceHubState
    let onClose: () -> Void

    @StateObject private var center = ResourceCenter.shared
    @State private var page: Page = .search
    @State private var lastHubInset = -1
    @State private var busySearch = ""

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(width: 1120, height: 720)
        .onReceive(state.$pageRequest) { p in
            guard let p else { return }
            page = p
            state.current = p
            state.clearRequest()
        }
        .onReceive(state.$pageNonce.dropFirst()) { _ in
            // 同一个页面被再次请求（例如停在设置页再点内核上的「资源中心」）
            if let p = state.pageRequest { page = p; state.current = p }
        }
        .onReceive(NotificationCenter.default.publisher(for: ResourceCenter.openSettingsNote)) { _ in
            page = .settings
            state.current = .settings
        }
        .onReceive(state.$keyword.compactMap { $0 }) { kw in
            // 内核首页搜了一次：窗口自己切回搜索页
            page = .search
            state.current = .search
            center.rememberKeyword(kw)
        }
        .onReceive(NotificationCenter.default.publisher(for: .resourceSearchRequested)) { note in
            // 推荐页点海报：直接在内核首页发起搜索，结果回到本窗口的搜索页
            guard let kw = note.object as? String, !kw.isEmpty else { return }
            page = .search
            state.current = .search
            busySearch = kw
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("com.local.AListHelper.searchKeyword"),
                object: kw, userInfo: nil, deliverImmediately: true
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .resourceManualPickRequested)) { note in
            // 推荐页详情里点了「自己选版本」：用这部剧的名字搜一遍，结果回到本窗口的搜索页，
            // 用户自己在链接列表里挑（搜索页检测到 ManualPickStore 就不会自动转存）。
            guard let it = note.object as? ResourceSearch.HotItem, !it.title.isEmpty else { return }
            page = .search
            state.current = .search
            busySearch = it.title
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("com.local.AListHelper.searchKeyword"),
                object: it.title, userInfo: nil, deliverImmediately: true
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { note in
            guard let w = note.object as? NSWindow, w.title.hasPrefix("AList Helper — 资源中心") else { return }
            reportOverlap(w)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMoveNotification)) { note in
            guard let w = note.object as? NSWindow, w.title.hasPrefix("AList Helper — 资源中心") else { return }
            reportOverlap(w)
        }
        .onAppear {
            if let w = NSApp.windows.first(where: { $0.title.hasPrefix("AList Helper — 资源中心") }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { reportOverlap(w) }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle.magnifyingglass")
                Text("资源中心").font(.system(size: 13, weight: .semibold))
                    .lineLimit(1).fixedSize()
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 8)

            // 和 Infuse 改名工具同一个位置、同一个样式：回到内核主界面
            Button(action: closeHub) {
                Label("返回 AListHelper", systemImage: "arrow.uturn.backward")
                    .font(.system(size: 11.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless)
            .help("关掉资源中心，回到 AListHelper 主界面")
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            ForEach(Page.allCases) { p in
                Button {
                    page = p
                    state.current = p
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: p.icon).frame(width: 16)
                        Text(p.rawValue)
                        Spacer()
                    }
                    .font(.system(size: 12, weight: page == p ? .semibold : .regular))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(page == p ? Color.accentColor.opacity(0.16) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
            }
            Spacer()
            quarkFooter
        }
        .frame(width: 180)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var detail: some View {
        switch page {
        case .search:
            SearchResultsView(
                keyword: state.keyword,
                folder: state.folder,
                results: state.results,
                searchNonce: state.searchNonce,
                folderPicker: folderPicker,
                onClose: closeHub
            )
        case .manualSeries:
            ManualShareView(folder: .tv)
        case .manualMovies:
            ManualShareView(folder: .movie)
        case .watch:
            SavedLinksView()
        case .hot:
            HotTabView()
        case .settings:
            ResourceSettingsView()
        }
    }

    /// 把资源中心窗口挡住内核窗口的程度告诉内核进程。
    ///
    /// 收起资源中心：先把「内核要让出的顶部高度」清零再关窗口。
    /// 以前只关窗口、不通知内核，内核顶部就给那块空白一直留着，主界面顶上是个大白框。
    private func closeHub() {
        lastHubInset = -1           // 强制下一次 reportOverlap 重新算
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.local.AListHelper.resultsWindowRect"),
            object: "0", userInfo: nil, deliverImmediately: true
        )
        DistLog.write("overlap 0 (closed)")
        onClose()
    }

    /// 两个窗口本来就叠着：内核在内、资源中心在外。外壳算出重叠高度，
    /// 内核把自己的内容和搜索条往下让这么多，于是两扇窗口叠在一起时，
    /// 上面的资源中心不遮住内核的搜索条，下面的内核还能看到自己的设置项。
    private func reportOverlap(_ window: NSWindow) {
        // 新布局：资源中心打开时内核窗口整体隐藏，不需要再让内核内容下移。
        // 旧逻辑会算出 0~250 的 inset，让内核设置页从资源中心旁边露出来，
        // 用户看到的就是「设置页外面还有一小块页面残留」。这里统一归零。
        guard lastHubInset != 0 else { return }
        lastHubInset = 0
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.local.AListHelper.resultsWindowRect"),
            object: "0", userInfo: nil, deliverImmediately: true
        )
        DistLog.write("overlap 0 (overlay only)")
    }

    /// 内核主窗口的位置：找另一个 AList 进程的 720 宽窗口。
    private func kernelWindowFrame() -> NSRect? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard let owner = w[kCGWindowOwnerName as String] as? String, owner.contains("AList Helper") else { continue }
            guard let b = w[kCGWindowBounds as String] as? [String: Any],
                  let height = b["Height"] as? Double, let width = b["Width"] as? Double,
                  let x = b["X"] as? Double, let y = b["Y"] as? Double else { continue }
            if height < 200 || width > 900 { continue }   // 跳过资源中心自己
            let screenHeight = NSScreen.screens.first?.frame.height ?? 900
            // CGWindow 坐标原点在左上，换算成 AppKit 的左下原点
            return NSRect(x: x, y: screenHeight - y - height, width: width, height: height)
        }
        return nil
    }

    private var folderPicker: Binding<ResourceCenter.MediaFolder> {
        Binding(
            get: { ResourceCenter.MediaFolder.fromStored(state.folder) },
            set: { state.folder = $0.rawValue }
        )
    }

    private var quarkFooter: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(center.isQuarkConnected ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(center.isQuarkConnected ? "夸克已连接" : "夸克未连接")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// 搜索状态从内核交接到窗口里。
/// 用一个小的 ObservableObject 传，而不是每次重建窗口——窗口重建会把点击
/// 搞得不灵，本文件顶部的注释里有详细原因。
/// 主线程之外也会被调用（内核通知回调），所以不加 @MainActor；
/// 真正碰 SwiftUI 的部分都在主线程上跑。
final class ResourceHubState: ObservableObject {
    /// 最近一次搜索的关键词
    @Published var keyword: String = ""
    /// 分类（剧集 / 电影；动漫已并入剧集）
    @Published var folder: String = ResourceCenter.MediaFolder.tv.rawValue
    /// 内核交过来的原始结果
    @Published var results: [ResourceSearch.Result] = []
    /// 每来一批新结果 +1，搜索页据此重新跑一遍识别与排序
    @Published var searchNonce: Int = 0
    /// 请求切到某一页（目前只用到搜索页）
    @Published var pageRequest: ResourceHubView.Page?
    /// 每次都 +1，用来区分「同一个页面被再次请求」（搜索页→搜索页、设置页→设置页）
    /// @Published 的同值赋值不会触发 onReceive，复用窗口时会漏掉。
    @Published var pageNonce: Int = 0
    /// 侧边栏真正停留的页面；重新打开窗口时停回这里，不要每次都弹回推荐页
    @Published var current: ResourceHubView.Page = .hot

    func request(_ page: ResourceHubView.Page) {
        pageRequest = page
        pageNonce += 1
    }

    /// 视图消费完之后清空：清空同时会把 nonce +1，避免「同一个页面再请求一次」被吞掉
    func clearRequest() {
        guard pageRequest != nil else { return }
        pageRequest = nil
        pageNonce += 1
    }

    func apply(keyword: String, folder: String, results: [ResourceSearch.Result]) {
        self.keyword = keyword
        self.folder = folder
        self.results = results
        self.searchNonce += 1
        self.request(.search)
    }
}

extension ResourceHubView.Page {
    /// 给外壳的 openResourceCenter(tab:) 用
    static func from(_ raw: String) -> ResourceHubView.Page {
        switch raw {
        case "watch": return .watch
        case "hot": return .hot
        case "settings": return .settings
        default: return .search
        }
    }
}
