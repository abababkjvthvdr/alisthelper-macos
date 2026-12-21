import SwiftUI

/// 「剧情简介 + 演员 / 配音」一块，推荐页详情浮层和资源中心搜索页共用。
///
/// 数据来源按条目走：
/// * B 站条目（`biliSeasonId > 0`）：先显示卡片上已有的简介 / 声优，缺的再去 `pgc/view/web/season` 补
/// * 腾讯 / 爱奇艺 / 优酷 条目：用卡片上带下来的官方简介；平台不提供演员表
/// * 只有 TMDB id 的条目（剧集 / 电影推荐）：走 `TmdbClient.credits`
struct MediaMetaBlock: View {
    let item: ResourceSearch.HotItem

    /// 一句话的时间：搜索页是用户一按回车就进来的，这里最多等这么久，
    /// 到点就先显示已有内容，不把整页卡在「正在取演员表…」
    var timeout: TimeInterval = 4

    @State private var loaded = false
    @State private var overview: String = ""
    @State private var cast: [String] = []
    @State private var loading = false

    private var displayOverview: String { overview.isEmpty ? item.overview : overview }
    private var isBili: Bool { item.biliSeasonId > 0 }
    private var unavailableText: String {
        if isBili { return "B 站上这部暂时没有简介" }
        if !item.biliPlatform.isEmpty { return "\(item.biliPlatform)上这部暂时没有简介" }
        return "暂无简介（TMDB 上没有写这部的内容）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("剧情简介").font(.system(size: 12, weight: .semibold))
                if displayOverview.isEmpty && loading {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在取简介…").font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                } else {
                    Text(displayOverview.isEmpty ? unavailableText : displayOverview)
                        .font(.system(size: 12))
                        .foregroundStyle(displayOverview.isEmpty ? .tertiary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(isBili ? "配音（B 站官方）"
                     : item.biliPlatform.isEmpty ? "演员 / 导演"
                     : "演员 / 导演（\(item.biliPlatform)不提供）")
                    .font(.system(size: 12, weight: .semibold))
                if loading && cast.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在取演员表…").font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                } else if cast.isEmpty {
                    Text("暂无演员信息").font(.system(size: 11)).foregroundStyle(.tertiary)
                } else {
                    FlowRow(spacing: 6, lineSpacing: 6) {
                        ForEach(Array(cast.enumerated()), id: \.offset) { _, name in
                            Text(name)
                                .font(.system(size: 11))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        }
                    }
                }
            }
        }
        .task(id: item.id) { await load() }
    }

    private func load() async {
        // 卡片自带的先用上（B 站搜索 / 榜单里就有声优和简介）
        overview = item.overview
        cast = item.castList
        if !overview.isEmpty && !cast.isEmpty && !(isBili && item.totalEpisodes <= 0) { return }

        loading = true
        defer { loading = false }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await fetch() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0.5, timeout) * 1_000_000_000))
                await MainActor.run { loading = false }      // 到点先放行，不拦着界面
            }
            await group.next()      // 谁先回来都行：数据到了就更新，到时间就先显示现有的
            group.cancelAll()
        }
    }

    private func fetch() async {
        if isBili {
            let anime = await AnimePoster.detailFull(seasonId: item.biliSeasonId)
            await MainActor.run {
                if overview.isEmpty, let a = anime, !a.evaluate.isEmpty { overview = a.evaluate }
                if cast.isEmpty, let a = anime, !a.actors.isEmpty {
                    cast = a.actors.split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces)
                                  .replacingOccurrences(of: "：", with: " ") }
                        .filter { !$0.isEmpty }
                }
            }
            return
        }
        // 只有 TMDB id 的条目（剧集 / 电影）：详情补简介、credits 补演员
        let rawId = item.tmdbNumericId
        guard !rawId.isEmpty else { return }
        let kind = item.tmdbKind.isEmpty ? "tv" : item.tmdbKind
        if overview.isEmpty, let d = await TmdbClient.shared.detail(id: rawId, kind: kind) {
            await MainActor.run { if overview.isEmpty { overview = d.item.overview } }
        }
        let credits = await TmdbClient.shared.credits(id: rawId, kind: kind)
        await MainActor.run { if cast.isEmpty { cast = credits } }
    }
}
