import SwiftUI

/// 推荐页。
///
/// 顶层分 国内 / 海外 两大类，各自再分 电影 / 剧集 / 动漫；
/// 排序支持 热度 / 评分 / 更新时间 / 上映时间；平台可以逐个筛选
/// （不选 = 该大类下所有平台合在一起）。
///
/// 海报右上角「追踪」：点一下就把这部剧加进追更并立刻转存一次，
/// 以后按「每天的时间点」自动巡检补新集。
struct HotTabView: View {
    @State private var region: Recommendations.Region = .domestic
    @State private var kind: Recommendations.Kind = .series
    /// 每个小类各自记自己的排序（动漫选热度、剧集选评分，互不影响）
    @State private var rankingByKind: [Recommendations.Kind: Recommendations.Ranking] = [:]
    /// 每次切分类/排序 +1，只有最新一次请求可以改界面（防止点快了互相覆盖）
    @State private var loadTicket: Int = 0
    @State private var pagesByKey: [String: Int] = [:]
    @State private var cache: [String: [ResourceSearch.HotItem]] = [:]
    @State private var items: [ResourceSearch.HotItem] = []
    @State private var loading = true
    @State private var page = 1
    @State private var status = ""
    @State private var seen: Set<String> = []
    @State private var tracking: Set<String> = []
    @State private var tracked: Set<String> = []
    /// 每部剧 TMDB 记录的总集数（id → 集数），卡片上显示「12 集」
    @State private var episodeCounts: [String: Int] = [:]
    /// 多季的剧：每一季各多少集（id → [12, 12]），详情里能选「第 2 季 1-12 集」
    @State private var seasonCounts: [String: [Int]] = [:]
    /// 点了海报、还没选版本的那部（详情浮层）
    @State private var detail: ResourceSearch.HotItem?

    @StateObject private var center = ResourceCenter.shared
    /// 榜单抓取自检（每天一次，失效会发 Bark，并在页面上写明「HTML 失效」）
    @StateObject private var rankHealth = RankHealth.shared
    /// B 站国创榜这次没拉到、用的是 TMDB 兜底数据
    @State private var bilibiliDown = false
    /// 这次国内动漫实际合并了哪几家（「来源」那一行显示）
    @State private var lastPlatformLine = ""
    /// 这次国内榜实际拿到的那几家（用来写排序说明）
    @State private var liveSources: [PlatformRank.Source] = []
    /// 推荐页**全部用 TMDB**（国内 / 海外、电影 / 剧集 / 动漫 都是），和 Infuse 一样以 TMDB 为准。
    /// 平台榜（B 站 / 腾讯 / 爱奇艺 / 优酷）只用于「搜索页按剧名找海报」，不再进推荐页。
    private var usesPlatforms: Bool { false }
    /// 兼容旧代码名：只有「国内 + 动漫」才谈得上 B 站国创榜的横幅 / 自检
    private var usesBilibili: Bool { usesPlatforms && kind == .anime }

    private var ranking: Recommendations.Ranking { rankingByKind[kind] ?? .popular }
    private var rankingBinding: Binding<Recommendations.Ranking> {
        Binding(get: { rankingByKind[kind] ?? .popular },
                set: { rankingByKind[kind] = $0 })
    }

    private let columns = [GridItem(.adaptive(minimum: 124), spacing: 14)]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            controls
            Divider()
            content
        }
        .task { await load(reset: true) }
        .overlay {
            if let d = detail {
                HotDetailView(item: d,
                              totalEpisodes: episodeCounts[d.id] ?? d.totalEpisodes,
                              tracked: tracked.contains(cleanTitle(d.title)),
                              busy: tracking.contains(cleanTitle(d.title)),
                              onClose: { detail = nil },
                              onTrack: { pick in Task { await track(d, pick: pick) } },
                              onChoose: {
                                  detail = nil
                                  // 手动挑版本：把这部剧交给搜索页，后面全由用户自己选
                                  ManualPickStore.put(d.tmdbItem(overview: d.overview).asSearchItem(overview: d.overview))
                                  NotificationCenter.default.post(name: .resourceManualPickRequested, object: d)
                              },
                              seasons: max(1, (seasonCounts[d.id] ?? []).count),
                              seasonEpisodes: seasonCounts[d.id] ?? [])
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 10) {
            Text("推荐").font(.system(size: 13, weight: .semibold))
            Text((TmdbClient.hasAccess || usesPlatforms)
                 ? "· \(region.rawValue)·\(kind.rawValue) · 共 \(items.count) 部"
                 : "· 海外榜需要 TMDB Key（设置里填）")
                .font(.caption).foregroundStyle(.secondary)
            if !status.isEmpty {
                Text(status).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer()
            Button {
                Task { await load(reset: false) }
            } label: {
                Label("换一批", systemImage: "arrow.clockwise").font(.system(size: 11))
            }
            .controlSize(.small)
            .disabled(loading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    // MARK: - 分类 / 排序 / 平台

    /// 分类 / 排序这一排（窗口窄时整排放进横向滑动，不再把右边挤掉）
    private var controlRow: some View {
        HStack(spacing: 12) {
            // 国内 / 海外
            Picker("", selection: $region) {
                ForEach(Recommendations.Region.allCases) { r in
                    Text(r.rawValue).tag(r)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 140)
            .onChange(of: region) { _, _ in
                platformsChanged()
            }

            // 电影 / 剧集 / 动漫
            Picker("", selection: $kind) {
                ForEach(Recommendations.Kind.allCases) { k in
                    Text(k.rawValue).tag(k)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)
            .onChange(of: kind) { _, _ in platformsChanged() }

            Text("排序").font(.system(size: 11)).foregroundStyle(.secondary)
            Picker("", selection: rankingBinding) {
                ForEach(Recommendations.Ranking.allCases) { r in
                    Text(r.rawValue).tag(r)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)
            .onChange(of: ranking) { _, _ in platformsChanged() }

            Spacer()
            }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 窗口窄的时候这一排会互相挤（分段控件宽度是写死的），
            // 挤不下就缩成可横向滑动的一排，不再把右边的「刷新」挤出画面。
            ViewThatFits(in: .horizontal) {
                controlRow
                ScrollView(.horizontal, showsIndicators: false) { controlRow }
            }

            HStack(spacing: 6) {
                Text("来源").font(.system(size: 11)).foregroundStyle(.secondary)
                Text(sourceText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                if kind == .anime && region == .domestic {
                    Text("· 儿童向（猪猪侠/喜羊羊）不算动漫，已排除")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// 当前大类汇总的平台列表。这就是真正的筛选条件：
    /// 榜里只会出现「这些平台上包月能直接看」的片子（参数见 `Recommendations.params`）。
    private var sourceText: String {
        if region == .overseas {
            return Recommendations.Platform.all(in: .overseas).map(\.rawValue).joined(separator: " · ")
                + "（TMDB 数据，只收这些平台上包月能看的）"
        }
        return "TMDB 数据 · " + Recommendations.Platform.all(in: region).map(\.rawValue).joined(separator: " · ")
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if loading && items.isEmpty {
            Spacer(); ProgressView("加载中…"); Spacer()
        } else if items.isEmpty {
            Spacer()
            VStack(spacing: 10) {
                if loading {
                    ProgressView().controlSize(.small)
                    Text("正在加载…").font(.caption).foregroundStyle(.secondary)
                } else {
                    Image(systemName: "film.stack").font(.system(size: 30)).foregroundStyle(.quaternary)
                    Text((TmdbClient.hasAccess || usesPlatforms)
                         ? (status.isEmpty ? "这个分类暂时没有结果，换个排序或稍后再试" : status)
                         : "海外榜需要 TMDB Key：设置里填 Key，或打开「公共 TMDB 通道」")
                        .foregroundStyle(.secondary)
                    if TmdbClient.hasAccess || usesPlatforms {
                        Button("重新加载") {
                            loadTicket += 1
                            let t = loadTicket
                            Task { await load(region: region, kind: kind, ranking: currentRanking, reset: true, ticket: t) }
                        }
                        .controlSize(.small)
                    }
                }
            }
            Spacer()
        } else {
            ScrollView {
                if usesBilibili && (bilibiliDown || rankHealth.isBroken("bilibili")) {
                    brokenBanner
                }
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(items) { it in
                        card(it)
                    }
                }
                .padding(16)
            }
        }
    }

    /// B 站国创榜抓不到时的横幅：说清楚「失效」+ 现在用的是兜底数据 + 手动重试。
    /// 不占掉整个列表——列表照常显示 TMDB 的兜底结果，动漫页永远进得去。
    private var brokenBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("B 站 / 腾讯 / 爱奇艺 / 优酷 现在都没拿到数据，下面是 TMDB 的动漫榜（热度不准，只作兜底）")
                    .font(.system(size: 11.5, weight: .medium))
                Text("四家接口都没回数据，可能改版或网络不通。每天会自动再检测一次，还行不通就再发 Bark。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("重新检测") {
                loadTicket += 1
                let t = loadTicket
                Task {
                    await RankHealth.shared.checkAll(announce: true, force: true)
                    await load(region: region, kind: kind, ranking: currentRanking, reset: true, ticket: t)
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private func card(_ it: ResourceSearch.HotItem) -> some View {
        let name = cleanTitle(it.title)
        let isTracking = tracking.contains(name)
        let isTracked = tracked.contains(name)
        return VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topTrailing) {
                Button {
                    // 海报 = 看详情（简介 / 演员）；要收下就直接点右上角「追踪」
                    detail = it
                } label: {
                    AsyncImage(url: URL(string: it.cover)) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable().aspectRatio(contentMode: .fill)
                        default:
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.secondary.opacity(0.12))
                                .overlay(Image(systemName: "film").foregroundStyle(.tertiary))
                        }
                    }
                    .frame(height: 168)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                VStack(alignment: .trailing, spacing: 4) {
                    if it.score > 0 {
                        Text(String(format: "%.1f", it.score))
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Capsule().fill(.black.opacity(0.55)))
                            .foregroundStyle(.yellow)
                    }
                    Button {
                        // 右上角「追踪」：不经过详情，直接把最新一集收进网盘
                        Task { await track(it) }
                    } label: {
                        HStack(spacing: 3) {
                            if isTracking {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: isTracked ? "checkmark" : "plus")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            Text(isTracked ? "已追踪" : "追踪")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(isTracked ? Color.green.opacity(0.9) : Color.accentColor.opacity(0.95)))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(isTracking || isTracked)
                    .help("加进追更，立刻转存一次，之后按定时自动补")
                }
                .padding(6)
            }

            Text(name)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                if !it.year.isEmpty { Text(it.year) }
                if !it.type.isEmpty { Text(it.type) }
                if let n = episodeCounts[it.id] { Text("\(n) 集") }
                if ranking != .popular, !it.updated.isEmpty { Text(it.updated) }
            }
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
        }
    }

    /// B 站标题去掉「中配版 / 日语版 / 国语版」后缀：资源站多半只标主干名
    private func biliKeyword(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        for suffix in [" 中配版", " 日语版", " 国语版", " 普通话版"] where s.hasSuffix(suffix) {
            s.removeLast(suffix.count)
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    private func cleanTitle(_ raw: String) -> String {
        var s = raw
        if let r = s.range(of: #"^【[^】]*】"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// 切大类 / 小类 / 排序：先秒显示这个组合上次的结果（有的话），同时去拉新的。
    ///
    /// 以前的毛病：点得快一点，几个请求同时在飞，慢的那个回来会把 items 覆盖成空，
    /// 而 loading 已经被先回来的请求关掉 → 界面变成「没有海报 + 暂时没有结果」。
    /// 现在：① 只认最后一次点击的请求；② 拉空了先留着旧列表，并标记成失败，下次自动重试。
    private func platformsChanged() {
        let k = key(region, kind, currentRanking)
        if let last = cache[k], !last.isEmpty {
            items = last
            loading = false
        } else {
            if items.isEmpty { loading = true }   // 已经有内容就别闪成空白
        }
        loadTicket += 1
        let ticket = loadTicket
        let r = region, kd = kind, rk = currentRanking
        Task { await load(region: r, kind: kd, ranking: rk, reset: true, ticket: ticket) }
    }

    // MARK: - 动作

    /// 点「追踪」：加进追更 + 立刻转存一次。
    /// 电影和剧集都落在「剧集」目录里（动漫也已并入剧集，改名规则一样）。
    private func track(_ it: ResourceSearch.HotItem, pick: TransferService.EpisodePick? = nil) async {
        let name = cleanTitle(it.title)
        // 选了「第 2 季」：搜索分享时必须带季名，否则搜到的是别的季的分享
        let seasonWord = (pick?.season ?? 0) > 0 ? " 第\(pick!.season)季" : ""
        // 搜索资源站用的关键词：B 站条目去掉「中配版 / 日语版」后缀，命中率高
        let keyword = (it.biliSeasonId > 0 ? biliKeyword(name) : name) + seasonWord
        // 选了一季就单独一个文件夹：`遮天 第2季 (2023)`，不会和第一季混在一起
        let seriesName = (pick?.season ?? 0) > 0 ? "\(name) 第\(pick!.season)季" : name
        let folderTitle = it.year.isEmpty ? seriesName : "\(seriesName) (\(it.year))"
        tracking.insert(name)
        defer { tracking.remove(name) }

        // 点的是电影就存「电影」，点的是剧/动漫就存「剧集」
        let isMovie = it.tmdbKind == "movie"
        let folder: ResourceCenter.MediaFolder = isMovie ? .movie : .tv
        let watch = center.addWatch(.init(title: folderTitle, keyword: keyword,
                                          folder: folder.rawValue, poster: it.cover,
                                          isMovie: isMovie, folderWasLearned: true))
        status = "正在追踪《\(name)》…"

        // 追踪当下：目录名先用 TMDB 正式名（`剧名 (年份)`），存进来就是对的
        let official = await center.resolvedFolderName(seriesName, kind: isMovie)
        if !official.isEmpty { center.updateWatch(id: watch.id) { $0.title = official } }
        let results = await ResourceSearch.search(keyword)
        let outcome = await TransferService.acquire(candidates: results,
                                                    title: official.isEmpty ? folderTitle : official,
                                                    folder: folder,
                                                    watchId: watch.id,
                                                    policy: .all,
                                                    center: center,
                                                    maxAttempts: 5,
                                                    pick: pick)
        // 结果要看得见：关掉弹窗，状态栏写清楚存了哪几集、目录名、改没改名
        detail = nil
        if outcome.ok {
            let eps = outcome.addedEpisodes
            var line = "《\(name)》已追踪"
            if eps.isEmpty {
                line += "（目录里已有这些集，没有重复保存）"
            } else {
                line += "（新增 \(eps.count) 集：第 \(eps.prefix(8).map(String.init).joined(separator: "、"))\(eps.count > 8 ? "…" : "") 集）"
            }
            if !outcome.organizedAs.isEmpty { line += "，已整理成 \(outcome.organizedAs)" }
            status = line
            Bark.push(title: "《\(name)》已追踪并存进网盘", body: TransferService.successSummary(outcome))
        } else {
            status = "《\(name)》已加入追更，但这次没转成：\(outcome.message)"
        }
        tracked.insert(name)
        center.updateWatch(id: watch.id) { $0.checkedAt = Date() }
    }

    /// 缓存键：大类 + 小类 + 该小类自己的排序
    private func key(_ region: Recommendations.Region,
                     _ kind: Recommendations.Kind,
                     _ ranking: Recommendations.Ranking) -> String {
        "\(region.rawValue)|\(kind.rawValue)|\(ranking.rawValue)"
    }

    /// 当前选中的大类 + 小类 + 该小类的排序
    private var currentRanking: Recommendations.Ranking { rankingByKind[kind] ?? .popular }

    private func load(reset: Bool) async {
        await load(region: region, kind: kind, ranking: currentRanking, reset: reset)
    }

    private func load(region: Recommendations.Region,
                      kind: Recommendations.Kind,
                      ranking: Recommendations.Ranking,
                      reset: Bool,
                      ticket: Int? = nil) async {
        // 只要还是「最新一次点击」才允许动界面，老请求回来直接作废
        func current() -> Bool { ticket == nil || ticket == loadTicket }
        if current() {
            loading = true
            // 新的一次加载：先把上一次残留的提示清掉，
            // 否则切到别的分类时还挂着「这一批没拉到」这种旧话。
            status = ""
        }
        // 不管这次是不是「最新那一票」，都要把转圈关掉：
        // 以前留在 current() 判断里，老请求回来时 loading 永远是 true，
        // 刷新按钮就一直灰着点不动。
        defer { loading = false }

        // 每个「大类 + 小类 + 排序」各自翻页、各自记住看到第几页，
        // 切回去还是原来的那批，不会把剧集的热度榜跟动漫的混在一起。
        let k = key(region, kind, ranking)
        var pageNo = reset ? 1 : (pagesByKey[k] ?? 1) + 1
        pagesByKey[k] = pageNo

        var fresh: [ResourceSearch.HotItem]
        if usesPlatforms {
            // 国内 动漫 / 剧集 / 电影：多平台合并（海报都是各自官方图，不需要 TMDB Key）
            //   动漫 = B 站 + 腾讯 + 爱奇艺 + 优酷
            //   剧集 / 电影 = 腾讯 + 爱奇艺（B 站国创榜、优酷动漫页里只有动漫）
            let bili = await ResourceSearch.domesticItems(kind: kind, ranking: ranking, page: pageNo)
            fresh = bili.items
            bilibiliDown = !bili.fromPlatforms
            liveSources = bili.sources
            // 这一行只写「有哪些家 + 这个排序谁缺字段」，缺的字段不是猜的，是各家接口里真没有
            lastPlatformLine = bili.sources.isEmpty
                ? ""
                : "合并 " + bili.sources.map(\.rawValue).joined(separator: " · ")
                    + PlatformSort.note(bili.sources, ranking: ranking)
            if fresh.isEmpty {
                // B 站和 TMDB 都没数据（接口改版/断网）：不要把这个分类卡死，
                // 下次重试；页面上写明「暂时拿不到」。
                fresh = await ResourceSearch.categoryItems(region: region, kind: kind,
                                                           ranking: ranking, page: pageNo)
            }
        } else {
            fresh = await ResourceSearch.categoryItems(region: region,
                                                       kind: kind,
                                                       ranking: ranking,
                                                       page: pageNo)
            // 同一页再拉一次（TMDB 偶发空 body 时它会回空数组）
            if fresh.isEmpty {
                fresh = await ResourceSearch.categoryItems(region: region,
                                                           kind: kind,
                                                           ranking: ranking,
                                                           page: pageNo)
            }
        }
        // 去重只排除「当前屏幕上这一屏」，不是把所有刷过的都记下来——
        // 以前那份排除表只增不减，刷几轮之后能刷的东西全被排掉，
        // 结果就是「刷一次就剩三个，再刷点不动」。
        let seenKey = k
        let shownSet = Set((cache[seenKey] ?? []).map(\.id))
        fresh = fresh.filter { !shownSet.contains($0.id) }
        if fresh.count < 6, pageNo > 1 {
            // 这一页跟当前屏重复太多（或者压根翻完了）：从头来，保证每次刷新有满一屏的东西
            pagesByKey[k] = 1
            if usesPlatforms {
                fresh = await ResourceSearch.domesticItems(kind: kind, ranking: ranking, page: 1).items
            } else {
                fresh = await ResourceSearch.categoryItems(region: region,
                                                           kind: kind,
                                                           ranking: ranking,
                                                           page: 1)
            }
            pageNo = 1
        }
        // 只有「当前正在看的组合」+「最新那次点击」才更新界面，慢回来的旧请求直接作废
        guard current(), region == self.region, kind == self.kind, ranking == currentRanking else { return }

        if fresh.isEmpty {
            // 拉空了（TMDB 偶尔 429/超时/这一页确实没有）：不要清空界面，也不要把它当成终点
            pagesByKey[k] = max(1, pageNo - 1)
            status = reset ? "这一批没拉到，稍后自动重试" : "没有更多了"
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                await load(region: region, kind: kind, ranking: ranking, reset: true)
            }
            return
        }
        // 一次最多铺满一屏（TMDB 每页 20 条，全给出来；以前只留 12 条）
        let maxCards = 20
        cache[k] = Array(fresh.prefix(maxCards))
        items = Array(fresh.prefix(maxCards))
        status = ""
        tracked = Set(center.watches.map { cleanTitle($0.title) })
        await loadEpisodeCounts(for: fresh)
    }

    /// 每张卡片补一下「共几集」：
    /// - B 站来的（国内动漫）：先看榜单里有没有，没有就查 B 站详情接口（不需要 TMDB Key）；
    /// - 其它：TMDB 总集数。取不到的就不显示。
    private func loadEpisodeCounts(for list: [ResourceSearch.HotItem]) async {
        for it in list where episodeCounts[it.id] == nil {
            if it.biliSeasonId > 0 {
                if it.totalEpisodes > 0 { episodeCounts[it.id] = it.totalEpisodes; continue }
                let n = await AnimePoster.detail(seasonId: it.biliSeasonId)?.total ?? 0
                if n > 0 { episodeCounts[it.id] = n }
                continue
            }
            let rawId = it.tmdbNumericId
            guard !rawId.isEmpty else { continue }
            let kindStr = it.tmdbKind.isEmpty ? "tv" : it.tmdbKind
            let n = await TmdbClient.shared.episodeCount(id: rawId, kind: kindStr)
            if n > 0 { episodeCounts[it.id] = n }
            // 多季的剧再查一次「每季多少集」：详情里就能选「第 2 季 1-12 集」
            if kindStr == "tv" {
                let per = await TmdbClient.shared.seasonEpisodeList(id: rawId, kind: kindStr)
                if per.count > 1 { seasonCounts[it.id] = per }
            }
        }
    }
}

extension Notification.Name {
    /// 推荐卡片被点击，请求切到搜索页并搜索该关键词（旧路径，保留兼容）
    static let resourceSearchRequested = Notification.Name("rc.searchRequested")
    /// 详情浮层里点了「自己选版本」：带着这部剧去搜索页，由用户自己挑链接
    static let resourceManualPickRequested = Notification.Name("rc.manualPick")
}
