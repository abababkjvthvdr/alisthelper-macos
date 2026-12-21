import SwiftUI

/// 推荐卡片点开后的详情浮层。
///
/// 只有「手动点海报进来」才存在（右上角「追踪」是直接收下，不经过这里），
/// 所以这里的按钮叫「用这部（自己选版本）」：点了才进资源列表挑链接。
///
/// 内容：海报 / 剧名 / 年份 / 类型 / 评分 / 简介 / 演员表。
struct HotDetailView: View {
    let item: ResourceSearch.HotItem
    /// TMDB 记录的总集数（0 = 不知道）
    var totalEpisodes: Int = 0
    let tracked: Bool
    let busy: Bool
    let onClose: () -> Void
    /// 点追踪时带上选集（全都存 / 只存这几集 / 从第几集起 / 某个区间）
    let onTrack: (TransferService.EpisodePick?) -> Void
    let onChoose: () -> Void
    /// 「存成：剧集/完美世界 (2021) {tmdb-124003}」——搜索页会传进来，推荐页为空
    var folderNote: String = ""
    /// 已经播到第几集（0 = 不知道，电影不传）
    var airedEpisodes: Int = 0
    /// 下一集的播出日期（空 = 没有）
    var nextAir: String = ""
    /// 一共几季（1 = 单季，不显示季选择）
    var seasons: Int = 1
    /// 每一季各多少集：`[2, 5]` = 第 1 季 2 集、第 2 季 5 集（空 = 不知道）
    var seasonEpisodes: [Int] = []

    /// 选集：和搜索页那四种完全一致
    @State private var pickMode: TransferService.EpisodePick.Mode = .all
    @State private var pickText = ""
    /// 只存第几季（0 = 哪一季都算）
    @State private var pickSeason = 0
    @State private var cast: [String] = []
    @State private var loadingCast = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                header
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        info
                        alternativesRow
                    }
                    .padding(18)
                }
                Divider()
                episodePicker
                Divider()
                footer
            }
            .frame(width: 720, height: 520)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.08)))
            .shadow(color: .black.opacity(0.28), radius: 24, y: 10)
        }
        .task(id: item.id) { await loadCast() }
        .task(id: item.id) { await loadBiliExtras() }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "film").foregroundStyle(.secondary)
            Text(item.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("关掉")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    // MARK: - 海报 + 基本信息

    /// 上半部分：**左边整张海报**（和推荐页卡片上那张一模一样大），
    /// 右边从上往下是 剧名 / 存成哪个目录 / 年份·类型·评分 / 官方简介 / 演员 / 导演。
    ///
    /// 用户的原话：「图 2 就是搜索完出现的海报那个页面」，要的就是这张海报当主角，
    /// 不是缩成一个小方块的封面。
    private var info: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 18) {
                AsyncImage(url: URL(string: item.cover)) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable().aspectRatio(contentMode: .fill)
                    default:
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.secondary.opacity(0.12))
                            .overlay(Image(systemName: "film").font(.system(size: 26)).foregroundStyle(.tertiary))
                    }
                }
                .frame(width: 210, height: 300)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                .overlay(alignment: .topTrailing) {
                    Button { onTrack(currentPick) } label: {
                        HStack(spacing: 3) {
                            if busy {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: tracked ? "checkmark" : "plus")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            Text(tracked ? "已追踪" : "追踪")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(tracked ? Color.green.opacity(0.9) : Color.accentColor.opacity(0.95)))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || tracked)
                    .help("全自动：按上面的保存方式挑分享、补齐缺集、收进网盘并改名，之后按定时自动补")
                    .padding(6)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(item.title)
                        .font(.system(size: 20, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(metaLine)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)

                    if item.score > 0 {
                        HStack(spacing: 4) {
                            Image(systemName: "star.fill").foregroundStyle(.orange)
                            Text(String(format: "%.1f", item.score)).font(.system(size: 13, weight: .semibold))
                            Text("/ 10").font(.system(size: 10)).foregroundStyle(.tertiary)
                        }
                    }

                    if !folderNote.isEmpty {
                        Label(folderNote, systemImage: "folder")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.green)
                            .lineLimit(2)
                            .help("点「追踪」就存到这个目录：剧的进「剧集」，电影的进「电影」")
                    }

                    if !displayOverview.isEmpty {
                        Text(displayOverview)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(9)
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }

                    if loadingCast {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("正在取演员表…").font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                    } else if !cast.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(castTitle).font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            FlowRow(spacing: 5, lineSpacing: 5) {
                                ForEach(Array(cast.prefix(14).enumerated()), id: \.offset) { _, name in
                                    Text(name)
                                        .font(.system(size: 10.5))
                                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                                }
                            }
                        }
                    }

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var castTitle: String {
        item.biliSeasonId > 0 ? "配音（B 站官方）" : "演员 / 导演"
    }

    /// 简介：B 站详情补上的优先，其次是卡片上带的
    private var displayOverview: String { extraOverview.isEmpty ? plainOverview : extraOverview }

    private var metaLine: String {
        var parts: [String] = []
        if !item.year.isEmpty { parts.append(item.year) }
        if !item.type.isEmpty { parts.append(item.type) }
        if item.biliSeasonId > 0 {
            // B 站来的：直接标出处，海报 / 简介都是官方数据
            parts.append("B 站")
            if !item.styles.isEmpty { parts.append(item.styles) }
        } else if !item.biliPlatform.isEmpty {
            // 腾讯 / 爱奇艺 / 优酷 来的：海报和简介也是各平台官方的
            parts.append(item.biliPlatform)
        }
        let total = max(totalEpisodes, extraTotal)
        if total > 0 { parts.append("共 \(total) 集") }
        if !item.updated.isEmpty { parts.append("更新 " + item.updated) }
        return parts.joined(separator: " · ")
    }

    /// 「不是这部？换一个」：搜索页会把 TMDB 候选带进来（推荐页为空）
    var alternatives: [(id: String, name: String, year: String, poster: String)] = []
    var onPickAlternative: ((String) -> Void)? = nil
    /// 没有海报时的「全站搜刮」：搜索页传进来的动作
    var onGatherAll: () -> Void = {}

    private var alternativesRow: some View {
        Group {
            if alternatives.count > 0, let onPickAlternative {
                VStack(alignment: .leading, spacing: 6) {
                    Text("不是这部？换一个").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(alternatives, id: \.id) { a in
                                Button { onPickAlternative(a.id) } label: {
                                    VStack(spacing: 4) {
                                        AsyncImage(url: URL(string: a.poster)) { ph in
                                            if case .success(let img) = ph {
                                                img.resizable().aspectRatio(contentMode: .fill)
                                            } else { Color.secondary.opacity(0.12) }
                                        }
                                        .frame(width: 54, height: 78)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                        .overlay(RoundedRectangle(cornerRadius: 6)
                                            .stroke(a.id == item.id ? Color.green : Color.clear, lineWidth: 2))
                                        Text(a.name).font(.system(size: 10)).lineLimit(1).frame(width: 62)
                                        Text(a.year).font(.system(size: 9)).foregroundStyle(.tertiary)
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("换成《\(a.name)》")
                            }
                        }
                    }
                }
            }
        }
    }

    /// 选集行：四种保存方式 —— **全都存 / 只存这几集 / 从第几集起 / 某个区间**。
    ///
    /// 用户的原话：「图1 那个页面不是有四种保存方式嘛，图2 就是搜索完出现的海报那个页面也要有」。
    /// 所以推荐页的详情、搜索页搜完弹出来的海报详情、搜索页标题栏，都挂这同一行。
    private var episodePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "list.number").font(.system(size: 11)).foregroundStyle(.secondary)
                Text("保存方式").font(.system(size: 11, weight: .medium))
                // 四个都摆出来，一眼能看到有四种，不是藏在下拉菜单里
                ForEach(TransferService.EpisodePick.Mode.allCases, id: \.self) { m in
                    Button {
                        pickMode = m
                        pickText = ""
                    } label: {
                        Text(m.title)
                            .font(.system(size: 11, weight: pickMode == m ? .semibold : .regular))
                            .padding(.horizontal, 9).padding(.vertical, 3)
                            .background(Capsule().fill(pickMode == m ? Color.accentColor.opacity(0.18)
                                                                    : Color.secondary.opacity(0.10)))
                            .foregroundStyle(pickMode == m ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(m == .all ? "缺哪集补哪集，整部都存" : m.title)
                }
                Spacer()
                if !airLine.isEmpty {
                    Text(airLine).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                        .help("选「从第几集起 / 某个区间」时按这个范围写，超过已经播出的集数没有资源可存")
                } else if totalText > 0 {
                    Text("TMDB 记了 \(totalText) 集").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
            }
            // 第几季：多季的剧才出现。用户要的是「多少季的多少集到多少集」，
            // 单季的剧（完美世界 338 集那种）不显示这一行，免得看着像又多个必填项。
            if seasonChoices > 1 {
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up").font(.system(size: 10)).foregroundStyle(.secondary)
                    Text("季").font(.system(size: 11)).foregroundStyle(.secondary)
                    // 季多的时候用下拉，别把这一行撑爆（以前一排下拉项会把按钮挤走）
                    Picker("", selection: $pickSeason) {
                        Text("哪一季都算").tag(0)
                        ForEach(1...min(seasonChoices, 30), id: \.self) { n in
                            Text(seasonLabel(n)).tag(n)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 168)
                    if let ep = seasonCount(pickSeason) {
                        Text("这一季 \(ep) 集").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    } else if pickSeason == 0 {
                        Text("选一季就只存这一季（年番 / 分季资源）").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }
                    Spacer()
                }
            }
            if pickMode != .all || pickSeason > 0 {
                HStack(spacing: 6) {
                    TextField(pickPlaceholder, text: $pickText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(width: 170)
                    if let p = currentPick {
                        Text(p.summary).font(.system(size: 10.5)).foregroundStyle(.green)
                    } else if pickMode != .all {
                        Text("没写对：比如 200 或 200-289").font(.system(size: 10.5)).foregroundStyle(.orange)
                    }
                    if pickMode != .all, let ep = seasonCount(pickSeason), let p = currentPick, !p.wantsAll {
                        // 一眼看出「这一季就这么多集」，输入框写超了会提示
                        let bad = [p.from, p.lower, p.upper].filter { $0 > ep }
                        if !bad.isEmpty {
                            Text("这一季只有 \(ep) 集，你写到了第 \(bad.max()!) 集")
                                .font(.system(size: 10.5)).foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    /// 总集数：调用方传的，或者 B 站详情补上的
    private var totalText: Int { max(totalEpisodes, extraTotal) }

    /// 「已经播到第几集 / 还差几集才会更新」：用来划出选集的范围。
    /// 用户的原话是「元数据也知道我搜出来的剧有几部、多少季的多少集到多少集」。
    private var airLine: String {
        guard airedEpisodes > 0 else { return "" }
        var s = "已经播到第 \(airedEpisodes) 集"
        if totalText > 0, totalText > airedEpisodes {
            s += "，还有 \(totalText - airedEpisodes) 集没播"
        }
        if !nextAir.isEmpty { s += "，下一集 \(nextAir)" }
        return s
    }

    private var pickPlaceholder: String {
        switch pickMode {
        case .only: return pickSeason > 0 ? "如 3 5 7（这一季的第几集）" : "如 200 205 或 200,289"
        case .from: return pickSeason > 0 ? "如 5" : "如 250"
        case .range: return pickSeason > 0 ? "如 1-12" : "如 200-289"
        case .all: return pickSeason > 0 ? "这一季全都要可以不填" : ""
        }
    }

    /// 某一季的集数（0 = 哪一季都算 → nil）
    private func seasonCount(_ n: Int) -> Int? {
        guard n > 0, n <= seasonEpisodes.count else { return nil }
        let v = seasonEpisodes[n - 1]
        return v > 0 ? v : nil
    }

    /// 资源站里这部剧的一季一般叫「第 N 番 / 第 N 季 / 第 N 部」——
    /// 遮天这种年番，TMDB 上只有「1 季 208 集」，实际分享是按「年番2 第12集」发的。
    /// 所以季选择不能只看 TMDB 的季数：长剧（>60 集）也给出来，地址栏上写明是「番」。
    private var seasonChoices: Int {
        let byEpisodes = totalText > 60 ? 12 : 1
        return max(seasons, byEpisodes)
    }

    private func seasonLabel(_ n: Int) -> String {
        if totalText > 60 && seasons <= 1 { return "第 \(n) 番（年番 / 分季资源）" }
        if let c = seasonCount(n) { return "第 \(n) 季（\(c) 集）" }
        return "第 \(n) 季"
    }

    private var currentPick: TransferService.EpisodePick? {
        var p = TransferService.EpisodePick.parse(mode: pickMode, text: pickText)
        // 「全都存」也要能带季：选第 2 季 + 全都存 = 只存第 2 季
        if p == nil, pickMode == .all, pickSeason > 0 {
            p = TransferService.EpisodePick.parse(mode: .all, text: "")
        }
        p?.season = pickSeason
        return p
    }

    // MARK: - 底部按钮

    private var footer: some View {
        HStack(spacing: 10) {
            Text("「追踪」= 按上面选的保存方式全自动：挑分享、补齐缺集、收进网盘、改名，并提示新增了几集 / 还差几集")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .lineLimit(2)
            Spacer()
            Button("关闭", action: onClose)
            Button {
                onTrack(currentPick)
            } label: {
                HStack(spacing: 4) {
                    if busy { ProgressView().controlSize(.mini) }
                    Text(tracked ? "已追踪" : "追踪")
                }
            }
            .disabled(busy || tracked)
            // 没有海报（TMDB 没收录 / 没匹配上）时也给一个明确入口：
            // 用户原话「要是真没有你也给我一个单独的按钮」——不能只能叠在某一条分享里存。
            if item.cover.isEmpty {
                Button("全站搜刮（没有海报也能存）") { onGatherAll() }
                    .disabled(busy)
                    .help("不需要海报：直接在 4 个资源站的全部结果里刮出这部剧的集，按上面的保存方式收进网盘")
            }
            Button("自己选版本（获取到网盘）", action: onChoose)
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.regular)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func loadCast() async {
        // B 站来的已经有官方「角色：声优」了，不用再打 TMDB
        if !biliCast.isEmpty { cast = biliCast; return }
        loadingCast = true
        defer { loadingCast = false }
        // 详情接口里的 id 是纯数字：`12345-tv` 拆回 12345 + tv；
        // `bili-46585` 是 B 站 id，没法当 TMDB id 用（tmdbNumericId 会给空）
        let parts = item.id.split(separator: "-", maxSplits: 1).map(String.init)
        let kind = item.tmdbKind.isEmpty ? (parts.count > 1 ? parts[1] : "tv") : item.tmdbKind
        let rawId = item.tmdbNumericId
        guard !rawId.isEmpty else { return }
        cast = await TmdbClient.shared.credits(id: rawId, kind: kind)
    }

    /// B 站来的条目：声优 + 简介 + 总集数（详情接口一次性补上，推荐榜里没有这些）
    @State private var biliCast: [String] = []
    @State private var extraOverview: String = ""
    @State private var extraTotal: Int = 0
    /// 腾讯 / 爱奇艺 / 优酷 卡片带来的官方简介（B 站条目走上面的 B 站补全）
    private var plainOverview: String {
        item.overview
    }

    private func loadBiliExtras() async {
        guard item.biliSeasonId > 0 else { return }
        biliCast = item.castList
        extraOverview = item.overview
        extraTotal = item.totalEpisodes
        if extraOverview.isEmpty || extraTotal <= 0 || biliCast.isEmpty {
            let enriched = await AnimePoster.enrich(AnimePoster.Anime(id: item.id,
                                                                     seasonId: item.biliSeasonId,
                                                                     title: item.title,
                                                                     cover: item.cover,
                                                                     episodeHint: item.updated,
                                                                     score: item.score,
                                                                     year: item.year,
                                                                     styles: item.styles,
                                                                     overview: item.overview,
                                                                     voiceActors: item.voiceActors,
                                                                     totalEpisodes: item.totalEpisodes))
            if extraOverview.isEmpty { extraOverview = enriched.overview }
            if extraTotal <= 0 { extraTotal = enriched.totalEpisodes }
            if biliCast.isEmpty { biliCast = enriched.castList }
        }
        if !biliCast.isEmpty { cast = biliCast; loadingCast = false }
    }
}

/// 简单的自动换行布局（Capsule 演员名用）。
struct FlowRow: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxWidth {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            x += s.width + spacing
            lineHeight = max(lineHeight, s.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            lineHeight = max(lineHeight, s.height)
        }
    }
}
