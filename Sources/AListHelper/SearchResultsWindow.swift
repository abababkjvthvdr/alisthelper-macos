import SwiftUI
import AppKit

/// 搜索页（资源中心窗口里的「搜索」）。
///
/// 内核只负责「搜」，把原始结果以 JSON 交过来；识别、挑版本、转存在这里做。
/// 界面刻意只给一个按钮：**获取到我的网盘**。点一下自动挑最好的夸克分享、
/// 补齐缺的集、落到「分类/剧名」目录，并把这部剧挂进自动追更。
struct SearchResultsView: View {
    /// 内核交过来的关键词
    let keyword: String
    /// 初始分类
    let folder: String
    /// 内核交过来的原始结果
    let results: [ResourceSearch.Result]
    /// 每来一批新结果 +1，用来重新识别
    let searchNonce: Int
    /// 与侧边栏/底部共享的分类
    @Binding var folderPicker: ResourceCenter.MediaFolder
    let onClose: () -> Void

    @StateObject private var center = ResourceCenter.shared

    @State private var query: String = ""
    @State private var candidates: [TmdbItem] = []
    @State private var loadingCandidates = false
    @State private var picked: TmdbItem?
    @State private var showAllCandidates = false
    @State private var busy = false
    @State private var status = ""
    @State private var doneTitle = ""
    @State private var linkSheet = false
    /// 窗口里重新搜索用的关键词（和内核交过来的是同一个名字时也要能重跑）
    @State private var activeKeyword: String = ""
    /// 用户手选了哪条分享（nil = 用默认推荐的）
    @State private var selectedURL: String?
    /// TMDB 记录的总集数（0 = 不知道）
    @State private var expectedEpisodes = 0
    /// 排好序的候选（相关度 + 集号是否超过总集数）
    @State private var ranked: [ResourceSearch.Result] = []
    /// 用户是「自己选版本」进来的（推荐页详情 → 自己选版本）：
    /// 这种模式下不自动挑第一条，等他自己点某条链接再转存。
    @State private var manualMode = false
    /// 手动挑版本时，这部剧一共多少集（TMDB），列表里显示「X/Y 集」
    @State private var manualTotal = 0
    /// 顶部剧卡对应的平台条目（B 站 / 优酷），简介和演员用它补
    @State private var pickedLookup: PlatformRank.Lookup?
    /// 这部剧的剧情简介（TMDB 详情或平台条目）
    @State private var pickedOverview: String = ""
    /// 正在查这部剧的资料（简介 / 演员 / 总集数）
    @State private var loadingMeta = false
    /// 「不是这部？换一个」展开的候选列表
    @State private var lookupItems: [PlatformRank.Lookup] = []
    /// 顶部剧卡右上角「追踪」点下去之后的状态：正在自动挑分享 / 已经收下
    /// 手动选集：「全都存」/「只存这几集」/「从第几集起」/「某一区间」
    @State private var pickMode: TransferService.EpisodePick.Mode = .all
    /// 输入框里正在敲的字（不参与任何联网/排序，只管显示）
    @State private var pickText = ""
    /// 顶部剧卡的正式目录名 `剧名 (年份) {tmdb-xxx}`（TMDB 搜到才有标记）
    @State private var officialFolder = ""
    @State private var tracking = false
    @State private var trackNote = ""
    @State private var trackedKey = ""
    /// 转存成功后的提示（弹窗 + 一行结果）
    @State private var successInfo: TransferService.Outcome?
    @State private var showSuccess = false
    /// 全站搜索后没找到目标集数时的明确提示（用户要求「没有的话给个提示」）
    @State private var noEpisodeNotice: String?
    /// 外层标题没写集数的链接，打开分享实测到的最大集号（url -> 集号）
    @State private var probedEpisodes: [String: Int] = [:]
    /// 探测批次：同一批结果只探一次，避免探测失败时和重排互相触发死循环
    @State private var probeGeneration = 0
    @State private var probedGeneration = -1
    /// 搜完之后先把**海报详情**弹出来（和推荐页点海报一模一样的那个页面）。
    /// 用户点「关掉」或「自己选版本」才看到下面的链接列表。
    ///
    /// **只有真的识别出这部剧才弹**：以前空的 `Bool` 一置 true 就弹，
    /// 结果打开资源中心（还没搜）也会蹦出一个「《》没在 TMDB 里对上」的空窗。
    @State private var posterOpen: PosterTarget?
    /// 海报详情里点「追踪」时的状态
    @State private var posterBusy = false
    /// 已经自动选好的那条分享（搜完自动挑一次，用户不用等）
    @State private var autoPicked = false
    /// 这部电影 / 剧有没有出第二季以上（推荐页详情选季用）
    @State private var seasonEpisodes: [Int] = []
    /// 候选为空时界面上写的「为什么没有海报」——直接写 TMDB 的真实状态，不猜
    @State private var emptyReason = ""
    /// 正在跑「全站搜刮」
    @State private var gatheringAll = false

    /// 被排除的分享：标题里写着这部剧、但**声称的集号明显超过 TMDB 总集数**（别的同名短剧）。
    /// 合集包已经在候选里了，不再放这里 —— 它们只是「会多传一些别的剧的文件」，
    /// 存的时候按文件名过滤掉就行。
    private var excludedCandidates: [ResourceSearch.Result] { cachedExcluded }
    /// 这部剧已经出了多少集 / 下一集什么时候播（TMDB `next_episode_to_air`）
    @State private var airedCount = 0
    @State private var nextAir = ""
    /// 结果每来一批 +1（排名等它稳定 0.5 秒再算，避免来回跳）
    @State private var rankNonce = 0
    /// 内核那边还在搜（资源站没全扫完）
    @State private var searching = false

    /// 搜索结果很多（实测 1585 条）时，**排序/过滤绝不能放在 SwiftUI 的 body 里**：
    /// body 每次点击都会重算一遍，`allQuark` 的排序比较器里每条要比 8 次正则，
    /// 1585 条 ≈ 1.5 万次比较 → 几十万次正则，主线程直接卡死（用户反馈「点一下就卡」）。
    /// 这些派生数据只在结果批次/剧名/集数变化时算一次，body 只读缓存。
    @State private var cachedQuarkCount = 0
    @State private var cachedAllQuark: [ResourceSearch.Result] = []
    @State private var cachedExcluded: [ResourceSearch.Result] = []
    @State private var cachedFullestURL: String?

    private var quarkCount: Int { cachedQuarkCount }
    private var mediaFolder: ResourceCenter.MediaFolder { folderPicker }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    candidateSection
                    listSection
                    statusSection
                }
                .padding(16)
            }
            Divider()
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: searchNonce) {
            probeGeneration &+= 1
            // 打开资源中心 / 切回搜索页都会触发这个 task：没有关键词就什么都不做。
            // 以前这里会照样去「识别《》」，然后弹一个空的详情窗 —— 用户还没搜呢。
            guard !activeKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            await loadCandidates(refresh: true)
        }
        .onReceive(TransferService.searchFinishedSignal) { _ in openPosterSheet() }
        .onChange(of: results.count) { _, _ in
            rankNonce &+= 1
            // 结果批次变了：立刻在后台重算排序/过滤缓存（不阻塞界面）
            Task { await rebuildDerivedData() }
        }
        .task(id: rankNonce) { await scheduleAutoPick() }
        .onReceive(TransferService.searchRunningSignal) { on in handleSearchRunning(on) }
        .modifier(CancelSearchWhenKeywordChanges(keyword: keyword, action: cancelSearch))
        .sheet(isPresented: $linkSheet) { linkList }
        .sheet(item: $posterOpen) { target in
            posterSheet(target.item).frame(minWidth: 720, minHeight: 520)
        }
        .alert("已经存进网盘", isPresented: $showSuccess, presenting: successInfo) { _ in
            Button("好") { }
        } message: { o in
            Text(TransferService.successSummary(o))
        }
        .alert("这次没存成", isPresented: Binding(get: { noEpisodeNotice != nil },
                                                   set: { if !$0 { noEpisodeNotice = nil } })) {
            Button("全站搜索并保存") {
                noEpisodeNotice = nil
                Task { await acquire(allSites: true) }
            }
            Button("知道了", role: .cancel) { noEpisodeNotice = nil }
        } message: {
            Text(noEpisodeNotice ?? "")
        }
        .task(id: rankNonce) {
            // 外层标题没写集数时，后台打开前几条分享实测一下，把真实集数补到列表上
            guard center.isQuarkConnected else { return }
            await probeMissingEpisodes(cachedAllQuark)
        }
    }

    // MARK: - 海报详情（搜完之后先看到的就是这个）

    /// 和推荐页点海报弹出来的是**同一个** `HotDetailView`：
    /// 海报 / 年份 / 评分 / 简介 / 演员 + 四种保存方式 + 「追踪」「自己选版本」。
    /// 播报位不放在被弹窗盖住的父视图上（macOS 的 sheet 会把下面整页压住，
    /// 「已经存进网盘」的提示就看不见了），而是挂在这一页自己的状态栏上。
    private func posterSheet(_ c: TmdbItem) -> some View {
        VStack(spacing: 0) {
            posterDetail(c)
            if !trackNote.isEmpty || busy || tracking {
                Divider()
                HStack(spacing: 8) {
                    if busy || tracking { ProgressView().controlSize(.small) }
                    Text(trackNote.isEmpty ? "正在挑分享、补齐缺集…" : trackNote)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                    Spacer()
                    if !trackNote.isEmpty, !tracking {
                        Button("看链接列表") { closePosterSheet() }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
        }
    }

    private func posterDetail(_ c: TmdbItem) -> some View {
        HotDetailView(item: posterItem(for: c),
                      totalEpisodes: expectedEpisodes,
                          tracked: trackedKey == c.id,
                          busy: posterBusy,
                          onClose: closePosterSheet,
                          onTrack: { pick in
                              pickMode = pick?.mode ?? .all
                              pickText = pick?.text ?? ""
                              Task { await trackFromPoster(c, pick: pick) }
                          },
                          onChoose: chooseVersionFromPoster,
                          folderNote: "存成：\(isMovieItem(c) ? "电影" : "剧集")/\(folderLabel(for: c))",
                          airedEpisodes: airedCount,
                          nextAir: nextAir,
                          seasons: max(1, seasonEpisodes.count),
                          seasonEpisodes: seasonEpisodes,
                          alternatives: candidates.map { (id: $0.id, name: $0.name, year: $0.year, poster: $0.poster) },
                          onPickAlternative: { id in
                              guard let c2 = candidates.first(where: { $0.id == id }) else { return }
                              picked = c2
                              expectedEpisodes = 0
                              pickedOverview = ""
                              seasonEpisodes = []
                              Task { await loadPickedMeta(c2) }
                          },
                          onGatherAll: {
                              posterOpen = nil
                              Task { await acquire(allSites: true) }
                          })
    }

    private func isMovieItem(_ c: TmdbItem) -> Bool { c.kind == "movie" || c.typeLabel == "电影" }

    /// TmdbItem（搜索页的识别结果）→ 详情页用的 `HotItem`
    private func posterItem(for c: TmdbItem) -> ResourceSearch.HotItem {
        let hit = lookupFor(c)
        let isMovie = c.kind == "movie" || c.typeLabel == "电影"
        let bili = c.id.hasPrefix("bili-") ? (Int(c.id.dropFirst(5)) ?? 0) : 0
        return ResourceSearch.HotItem(id: c.id,
                                      title: c.name,
                                      cover: c.poster,
                                      year: c.year,
                                      type: isMovie ? "电影" : "剧集",
                                      score: c.rating,
                                      updated: hit?.episodeHint ?? c.updated,
                                      overview: c.overview.isEmpty ? pickedOverview : c.overview,
                                      tmdbKind: c.kind,
                                      biliSeasonId: bili,
                                      totalEpisodes: expectedEpisodes)
    }

    private var posterCandidate: TmdbItem? { picked ?? candidates.first }

    /// 内核开始搜 / 搜完的状态：开始搜就整页清回「正在搜索」
    @MainActor
    private func handleSearchRunning(_ on: Bool) {
        searching = on
        // 开始搜：直接把详情弹窗收起来（不管用户是不是手动改的里边内容），
        // 再清掉上一部的海报 / 链接 / 追踪状态。
        if on {
            posterOpen = nil
            manualMode = false
            resetForNewSearch()
        }
    }

    /// 搜完（或者用户点海报标题）时弹详情
    private func openPosterSheet() {
        guard !manualMode else { return }
        // 识别出是哪部剧才弹；没识别出来就什么都不弹（后台静默），
        // 用户在一页里直接看到「没匹配到」的说明和「获取到我的网盘」按钮。
        guard let c = posterCandidate else { return }
        posterOpen = PosterTarget(item: c)
    }

    /// 关掉详情：回到链接列表（列表里也能直接选四种保存方式 + 存）
    private func closePosterSheet() {
        posterOpen = nil
    }

    /// 详情里点「自己选版本」：关弹窗，落到图1 那个页面自己挑链接
    private func chooseVersionFromPoster() {
        posterOpen = nil
        manualMode = true
        status = "自己选：点一条链接，再点右下角「获取到我的网盘」"
    }

    /// 详情里点「追踪」：和推荐页一样全自动 —— 自动挑分享、补齐缺集、收进同一个文件夹、改名、提示。
    private func trackFromPoster(_ c: TmdbItem, pick: TransferService.EpisodePick?) async {
        guard !posterBusy else { return }
        // 弹窗一直开着：进度和「新增了几集 / 还差几集」直接写在弹窗底部，
        // 以前弹窗一关就只剩背后那页的状态栏，用户在弹窗前面根本看不到结果。
        posterBusy = true
        trackNote = pick?.wantsAll == false ? "正在按「\(pick!.summary)」挑分享、补齐缺集…" : "正在挑分享、补齐缺集、收进网盘并改名…"
        await trackThis(c, pick: pick)
        posterBusy = false
    }

    private func scheduleAutoPick() async {
        guard !loadingCandidates, !searching else { return }
        try? await Task.sleep(nanoseconds: 500_000_000)
        await autoPickBestShare()
    }

    /// 搜完之后自动挑一条最全的分享（只是预先点亮，不会自己存）
    private func autoPickBestShare() async {
        guard !manualMode, !busy, selectedURL == nil, !autoPicked,
              !orderedCandidates.isEmpty else { return }
        autoPicked = true
        let pool = orderedCandidates
        let title = targetFolderName
        let best = await TransferService.ranked(candidates: pool, title: title,
                                                haveEpisodes: [], alreadySaved: [],
                                                policy: .all, ignoreUsed: true)
        if let top = (best.first ?? pool.first), selectedURL == nil {
            selectedURL = top.url
        }
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索剧名", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
                .onSubmit { fireSearch() }
            Button("搜索") { fireSearch() }
                .controlSize(.small)
            Text("夸克 \(quarkCount) 条")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            if !center.isQuarkConnected {
                Button {
                    // 只发通知，窗口本身保持不变：
                    // 之前这里还会把本窗口切成「连接提示页」，NSHostingView 换内容时
                    // 界面状态很脆（点击看起来没反应）。资源中心会叠在上面，
                    // 扫码登录完关掉它，这里直接点「获取到我的网盘」就行。
                    NotificationCenter.default.post(name: .rcOpenResourceCenter, object: nil)
                } label: {
                    Label("先去连接夸克", systemImage: "qrcode")
                        .font(.system(size: 11))
                }
                .controlSize(.small)
            }
            Button("关闭") { onClose() }
                .keyboardShortcut(.escape)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: - 候选剧（海报）

    private var candidateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                sectionTitle("选出要追的这部剧")
                if loadingCandidates || searching {
                    ProgressView().controlSize(.small)
                }
                if searching {
                    Text("正在扫资源站，剩下的资源站扫完会自动弹海报详情")
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
                Spacer()
                if let main = picked ?? candidates.first {
                    // 回到「图2 那种」海报详情：四种保存方式都在那里，点「追踪」全自动
                    Button {
                        picked = main
                        posterOpen = PosterTarget(item: main)
                    } label: {
                        Label("看海报详情（追踪 / 选保存方式）", systemImage: "rectangle.on.rectangle")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    .help("和推荐页点海报一模一样：简介、演员、四种保存方式，点「追踪」全自动存进网盘并改名")
                }
                if candidates.count > 1 {
                    Button(showAllCandidates ? "收起" : "不是这部？换一个") {
                        showAllCandidates.toggle()
                        if showAllCandidates && lookupItems.isEmpty {
                            Task {
                                lookupItems = await PlatformRank.lookup(keyword: keyword, limit: 8)
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }

            if candidates.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "film.stack").foregroundStyle(.tertiary)
                    // 写清楚是哪一步没成：TMDB Key 失效 / 网络不通 / 真的没这部剧
                    Text(emptyReason.isEmpty
                         ? "没在 TMDB 里匹配到《\(keyword)》，可以直接按关键词获取"
                         : emptyReason)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
            } else {
                // 和推荐页一样的海报墙（TMDB 元数据那张海报），点哪张就换成哪部，
                // 想细看 / 选保存方式再点「看海报详情」或直接点海报。
                if let main = picked ?? candidates.first {
                    candidateCard(main)
                }
                if candidates.count > 1 {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("不是这部？点海报换一个")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 10) {
                                ForEach(candidates.filter { $0.id != (picked ?? candidates.first)?.id }) { c in
                                    Button {
                                        picked = c
                                        expectedEpisodes = 0
                                        pickedOverview = ""
                                        status = ""
                                        Task { await loadPickedMeta(c) }
                                    } label: {
                                        VStack(spacing: 4) {
                                            poster(url: c.poster, width: 86, height: 122)
                                            Text(c.name)
                                                .font(.system(size: 10.5))
                                                .lineLimit(1)
                                                .frame(width: 86)
                                            Text([c.typeLabel, c.year].filter { !$0.isEmpty }.joined(separator: " "))
                                                .font(.system(size: 9))
                                                .foregroundStyle(.tertiary)
                                                .frame(width: 86)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .help("换成《\(c.name)》")
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(height: 160)
                    }
                }
            }
        }
    }

    /// 顶部剧卡：海报 + 剧名 + 年份/类型/评分 + 夸克资源数 + **剧情简介 + 演员表**
    /// （演员 / 简介和推荐页详情一样，用 B 站 / 平台官方数据，不是干的占位）
    private func candidateCard(_ c: TmdbItem) -> some View {
        let isPicked = picked?.id == c.id
        let hit = lookupFor(c)
        return HStack(alignment: .top, spacing: 16) {
            // 有的剧平台那边就没有海报：照样出这张卡，只是左边换成占位图（不给保存） 
            poster(url: c.poster, width: 168, height: 236)
                .overlay(alignment: .topTrailing) {
                    // 和推荐页海报一样：右上角一颗「追踪」，点一下自动用集数最对得上的那条分享收进网盘
                    Button {
                        Task { await trackThis(c) }
                    } label: {
                        HStack(spacing: 3) {
                            if tracking && isPicked {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: trackedKey == c.id ? "checkmark" : "plus")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            Text(trackedKey == c.id ? "已追踪" : "追踪")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(trackedKey == c.id ? Color.green.opacity(0.9)
                                                                      : Color.accentColor.opacity(0.95)))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(tracking)
                    .help("一键追踪：自动挑和 TMDB 集数最对得上的分享，收进网盘并挂进追更（写了选集就只存那几集）")
                    .padding(6)
                }
                .overlay(alignment: .bottomLeading) {
                    if isPicked {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.white, .green)
                            .padding(6)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isPicked ? Color.green : Color.clear, lineWidth: 2)
                )

            VStack(alignment: .leading, spacing: 10) {
                Text(c.name)
                    .font(.system(size: 17, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                // 存进网盘的正式名：`完美世界 (2021) {tmdb-124003}`
                // 以前只有存完才知道，用户会以为「tmdb 标记没了」
                if !folderLabel(for: c).isEmpty {
                    Label("存成：\(folderLabel(for: c))", systemImage: "folder")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(TimedRename.tmdbID(inFolderName: folderLabel(for: c)) != nil
                                         ? Color.green : Color.orange)
                        .textSelection(.enabled)
                        .help(TimedRename.tmdbID(inFolderName: folderLabel(for: c)) != nil
                              ? "已对上 TMDB，目录会带 {tmdb-id} 标记"
                              : "TMDB 没搜到同名条目，暂时只能按名字存")
                }
                HStack(spacing: 8) {
                    Text(c.typeLabel)
                    if !c.year.isEmpty { Text(c.year) }
                    if c.rating > 0 {
                        Label(String(format: "%.1f", c.rating), systemImage: "star.fill")
                            .foregroundStyle(.orange)
                    }
                    Text(versionCountText(for: c))
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                // 资料来迟了就一直转圈会让人以为卡住：先显示已有的，缺的再补
                if loadingMeta && pickedOverview.isEmpty && isPicked {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在取简介 / 演员…").font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                } else {
                    // TMDB 主力：简介 / 演员直接从 TMDB 取；平台条目用平台官方数据
                    MediaMetaBlock(item: metaItem(for: c, lookup: hit), timeout: 4)
                }
                if !trackNote.isEmpty && isPicked {
                    Text(trackNote)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.05)))
        .contentShape(Rectangle())
        .onTapGesture {
            picked = c
            status = ""
            Task { await loadPickedMeta(c) }
        }
    }

    /// 顶部剧卡 → 简介 / 演员块用的 `HotItem`：TMDB 条目走 TMDB 详情 + credits，
    /// 平台条目带平台官方简介（优酷没有演员表就显示「优酷不提供」而不是假的占位）。
    private func metaItem(for c: TmdbItem, lookup: PlatformRank.Lookup?) -> ResourceSearch.HotItem {
        var hot = hotItem(for: c, lookup: lookup)
        if c.id.hasPrefix("bili-") || lookup != nil, let l = lookup {
            hot.voiceActors = l.cast
        }
        return hot
    }

    /// TmdbItem（顶部剧卡）→ 详情 / 简介块用的 `HotItem`
    private func hotItem(for c: TmdbItem, lookup: PlatformRank.Lookup?) -> ResourceSearch.HotItem {
        if let l = lookup, l.source == .bilibili {
            return ResourceSearch.HotItem(id: c.id, title: c.name, cover: c.poster, year: c.year,
                                          type: "动漫", score: c.rating, updated: l.episodeHint,
                                          overview: l.overview.isEmpty ? c.overview : l.overview,
                                          tmdbKind: "tv", biliSeasonId: Int(l.nativeId) ?? 0,
                                          voiceActors: l.cast)
        }
        if let l = lookup {
            // 平台条目（优酷等）：海报 / 简介 / 集数都是平台官方的
            return ResourceSearch.HotItem(id: c.id, title: c.name, cover: c.poster, year: c.year,
                                          type: l.kind.isEmpty ? "剧集" : l.kind, score: l.score,
                                          updated: l.episodeHint,
                                          overview: l.overview.isEmpty ? c.overview : l.overview,
                                          tmdbKind: "tv", biliPlatform: l.sourceName)
        }
        return ResourceSearch.HotItem(id: c.id, title: c.name, cover: c.poster, year: c.year,
                                      type: c.typeLabel, score: c.rating, updated: "",
                                      overview: c.overview.isEmpty ? pickedOverview : c.overview,
                                      tmdbKind: c.kind)
    }

    /// 点了剧卡 / 选定了这部剧：把简介、总集数补齐（只补一次，失败也不卡界面）
    private func loadPickedMeta(_ c: TmdbItem) async {
        loadingMeta = true
        defer { loadingMeta = false }
        // 正式目录名（带 {tmdb-id}）：TMDB 命中才会带标记
        let wantKind: Bool? = c.kind == "movie" ? true : false
        let name = await ResourceCenter.shared.resolvedFolderName(c.name, kind: wantKind)
        if picked?.id == c.id || picked == nil {
            // 已经带 {tmdb-x} 就别再叠年份；否则用 TMDB 的正式名
            officialFolder = TimedRename.tmdbID(inFolderName: name) != nil ? name : c.folderName
        }
        // 先拿「每季多少集」，再算「已经播到第几集」（第 2 季第 3 集 = 前面各季 + 3）
        if seasonEpisodes.isEmpty, let rawId = tmdbIdOf(c), c.kind == "tv" {
            // 多季的剧（遮天 第 1/2 季…）：详情里要能选「第几季的多少集」
            seasonEpisodes = await TmdbClient.shared.seasonEpisodeList(id: rawId, kind: c.kind)
        }
        if airedCount == 0, let rawId = tmdbIdOf(c), c.kind == "tv" {
            let air = await TmdbClient.shared.airStatus(id: rawId, seasonTotals: seasonEpisodes)
            airedCount = air.aired
            nextAir = air.nextDate
        }
        if pickedOverview.isEmpty {
            if let rawId = tmdbIdOf(c) {
                if let d = await TmdbClient.shared.detail(id: rawId, kind: c.kind) {
                    pickedOverview = d.item.overview
                    if expectedEpisodes == 0 { expectedEpisodes = d.episodes }
                }
            } else if c.id.hasPrefix("bili-"), let sid = Int(c.id.dropFirst(5)) {
                if let d = await AnimePoster.detail(seasonId: sid) {
                    pickedOverview = d.evaluate
                    if expectedEpisodes == 0 { expectedEpisodes = d.total }
                }
            }
        }
    }

    /// TmdbItem 里真正的 TMDB 数字 id（`12345-tv` / `12345`）；平台条目（`bilibili-46585`）返回 nil
    private func tmdbIdOf(_ c: TmdbItem) -> String? {
        let head = c.id.split(separator: "-").first.map(String.init) ?? c.id
        guard let n = Int(head), n > 0 else { return nil }
        return String(n)
    }

    /// 用户换了关键词：把上一部的结果立刻清掉，不再显示「选出要追的这部剧 = 上一部」
    private func cancelSearch() {
        resetForNewSearch()
    }

    /// 换了关键词 / 开始重新搜：上一部的海报、链接、追踪状态全部清掉
    private func resetForNewSearch() {
        posterOpen = nil
        selectedURL = nil
        autoPicked = false
        trackNote = ""
        trackedKey = ""
        doneTitle = ""
        ranked = []
        expectedEpisodes = 0
        manualTotal = 0
        pickedLookup = nil
        lookupItems = []
        pickedOverview = ""
        candidates = []
        picked = nil
        officialFolder = ""
        busy = false
        loadingCandidates = false
        loadingMeta = false
        status = "正在搜索《\(keyword)》…"
    }

    /// 列表区：查资料时只转圈、不显示上一部的旧数据（这就是之前「图1 卡一会儿」的地方）
    private var listSection: some View {
        Group {
            if loadingCandidates || searching {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(0..<4, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.secondary.opacity(0.10))
                            .frame(height: 34)
                    }
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(status.isEmpty ? "正在搜索《\(keyword)》…" : status)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            } else {
                versionSection
            }
        }
    }

    /// 顶部剧卡「追踪」：和推荐页一样一键收下。
    ///
    /// 「最适合的分享」= 和 TMDB 记录集数对得上的那条：
    /// 1. 先拿这部剧的总集数（TMDB；没填 Key 时用 B 站详情）
    /// 2. 把夸克分享按「标题对得上 + 集号不超过总集数 + 集数最多」排序（`TransferService.ranked`）
    /// 3. 按这个顺序一条条试，带着集数核对转存；全都不对才有提示
    private func trackThis(_ c: TmdbItem, pick: TransferService.EpisodePick? = nil) async {
        guard !tracking else { return }
        picked = c
        tracking = true
        trackNote = ""
        defer { tracking = false }

        let title = c.name
        let isMovie = c.kind == "movie" || c.typeLabel == "电影"
        let folder: ResourceCenter.MediaFolder = isMovie ? .movie : .tv
        var episodes = expectedEpisodes
        if episodes == 0 {
            // 平台条目（bili-…）用 B 站详情；TMDB 条目用 TMDB
            if c.id.hasPrefix("bili-"), let sid = Int(c.id.dropFirst(5)) {
                episodes = await AnimePoster.detail(seasonId: sid)?.total ?? 0
            } else {
                episodes = await TransferService.expectedEpisodes(title: title)
            }
            expectedEpisodes = episodes
        }

        // 选了「第 2 季」：搜索关键词要带上季，不然拿第一季的分享来补
        let seasonWord = (pick?.season ?? 0) > 0 ? " 第\(pick!.season)季" : ""
        // 目录名也带上季：`遮天 第2季` 单独一个文件夹，不会和第一季混在一起
        let seriesTitle = (pick?.season ?? 0) > 0 ? "\(title) 第\(pick!.season)季" : title
        let watch = center.addWatch(.init(title: c.year.isEmpty ? seriesTitle : "\(seriesTitle) (\(c.year))",
                                          keyword: title + seasonWord,
                                          folder: folder.rawValue, poster: c.poster,
                                          isMovie: isMovie, folderWasLearned: true))

        let quark = results.filter { $0.isQuark }
        let related = quark.filter { TransferService.relevant($0, target: title) }
        let pool = related.isEmpty ? quark : related
        // 手动选集了：追踪也只存这几集（没选集就按原来的自动补集）
        let pick = pick ?? episodePick
        let outcome = await TransferService.acquire(candidates: pool,
                                                    title: seriesTitle,
                                                    folder: folder,
                                                    watchId: watch.id,
                                                    policy: .all,
                                                    center: center,
                                                    maxAttempts: 5,
                                                    pick: pick)
        if outcome.ok {
            trackedKey = c.id
            successInfo = outcome
            showSuccess = true
            // 推送放在改名**全部完成之后**（用户的要求：全完事了再推送）。
            // 以前这里是转存一结束就 push，手机上收到的「已存进网盘」其实还没改名。
            if outcome.renamed {
                Bark.push(title: "《\(title)》已追踪并存进网盘", body: TransferService.successSummary(outcome))
            } else {
                Bark.push(title: "《\(title)》已存进网盘（改名待补）",
                          body: TransferService.successSummary(outcome) + "\n⚠️ 改名没完成，下次巡检会再试")
                TimedScheduler.shared.log("《\(title)》改名未完成，推送已注明")
            }
            if let pick, !pick.wantsAll {
                trackNote = "已追踪，只存了\(pick.summary)：\(outcome.message)"
            } else {
                trackNote = episodes > 0
                    ? "已追踪并收进网盘（按 \(episodes) 集核对过）：\(outcome.message)"
                    : "已追踪并收进网盘（没有查到总集数，按集数最多的一条）：\(outcome.message)"
            }
        } else {
            trackNote = "已加入追更，但这次没转成：\(outcome.message)"
        }
        status = trackNote
    }

    // MARK: - 版本（挑一条分享）—— 排序 / 过滤

    /// 展示顺序：先「对得上」的，再「可能不是这部」的（标题对不上或集号超总集数）。
    private var orderedCandidates: [ResourceSearch.Result] {
        if !ranked.isEmpty { return ranked }
        return allQuark.filter { qualifies($0) }
    }

    /// 是否够格进推荐：标题里真写了这部剧，且集号没有超过 TMDB 记录的总集数。
    ///
    /// **合集包现在照样可以用**（用户最新要求）：「合集包也不是不行，就是里面有很多剧吗，
    /// 只保存我搜索那个剧，剩下和我搜索的剧不一样就不要」。
    /// 所以合集包不再被藏起来/排除，靠的是**按文件挑**：只存属于这部剧的文件，
    /// 标题里挂着的别的剧（`诛仙 …mp4`、`死灵法师 第3集.mp4`）一律不进来。
    private func qualifies(_ r: ResourceSearch.Result) -> Bool {
        guard r.isQuark, TransferService.matches(r.title, target: targetFolderName) != nil else { return false }
        return !overEpisodeCount(r)
    }

    /// 这条分享「声称的集号」是不是明显不是这部剧。
    /// TMDB 的 338 是**全剧总集数**，腾讯目前只更新到 288——两者都对；只有超过总集数才排除。
    private func overEpisodeCount(_ r: ResourceSearch.Result) -> Bool {
        // 手动选集时以用户选的集号为准：年番按连续编号，TMDB 常只记第一季集数
        guard pickMode == .all, expectedEpisodes > 0, let ep = Int(r.episodeTag) else { return false }
        return ep > expectedEpisodes
    }

    private var tmdbTotal: Int { expectedEpisodes }

    /// 选中的那条分享的标题（空 = 用默认推荐）
    private var selectedStyle: String { selectedURL.flatMap { u in results.first { $0.url == u }?.title } ?? "" }

    private func versionRow(_ r: ResourceSearch.Result, index: Int, backup: Bool) -> some View {
        let isSelected = selectedURL == r.url || (!manualMode && selectedURL == nil && index == 0)
        return HStack(spacing: 8) {
            Text(isSelected ? (manualMode ? "已选" : (selectedURL == nil ? "推荐" : "已选")) : (backup ? "备选" : "推荐"))
                .font(.system(size: 9.5, weight: .medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill((isSelected ? Color.green : Color.secondary).opacity(0.15)))
                .foregroundStyle(isSelected ? .green : .secondary)
            Text(clean(r.title))
                .font(.system(size: 11.5))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !r.episodeTag.isEmpty {
                let over = overEpisodeCount(r)
                tag("第 \(r.episodeTag) 集", color: over ? .orange : .green)
                    .help(over ? "集号超过 TMDB 记录的 \(expectedEpisodes) 集，可能不是这部剧" : "")
            } else if let probed = probedEpisodes[r.url], probed > 0 {
                tag("实测至 \(probed) 集", color: .green)
                    .help("标题没写集数，已打开这条分享确认里面最到第 \(probed) 集")
            }
            if r.url == fullestURL {
                tag(manualTotal > 0 ? "集数最多（\(r.episodeTag)/\(manualTotal) 集）" : "集数最多", color: .purple)
            }
            tag(r.qualityLabel, color: .blue)
            if TransferService.isMultiShowBundle(r.title) {
                tag("多剧合集", color: .orange)
                    .help("这条分享里还挂着别的剧，但**只会存属于本剧的集**：文件名里写着别的剧名的（诛仙/死灵法师…）一律不要")
            } else if r.isMegaPack || TransferService.looksLikeFullPack(r.title) {
                tag("全集合集", color: .orange)
                    .help("整部剧打包的分享：一次给很多集，系统照样只挑属于本剧的")
            }
            if !r.datetime.isEmpty {
                Text(String(r.datetime.prefix(10)))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(isSelected ? 0.12 : 0.04)))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(isSelected ? Color.green.opacity(0.5) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture { selectedURL = (selectedURL == r.url) ? nil : r.url }
        .help(r.title)
    }

    /// 全部夸克结果，按字面相关度排（不过滤，供手动挑选）—— 结果变化时算一次并缓存
    private var allQuark: [ResourceSearch.Result] { cachedAllQuark }

    /// 结果批次 / 剧名 / 总集数变化时，一次性算好所有昂贵派生数据。
    /// 放后台线程，避免占住主线程；正则结果已有 NSCache，这里只做一次线性扫描 + 排序。
    private func rebuildDerivedData() async {
        let target = targetFolderName
        let snapshot = results
        let expected = expectedEpisodes
        let probed = probedEpisodes
        let derived = await Task.detached(priority: .utility) {
            let quark = snapshot.filter(\.isQuark)
            // 标题没写集数时，用后台实测到的集号参与排序与「集数最多」判定
            func epOf(_ r: ResourceSearch.Result) -> Int {
                max(ResourceSearch.Result.maxEpisode(in: r.title), probed[r.url] ?? 0)
            }
            // TG 频道来源优先展示：site 以 "telegram:" 开头的排前面。
            // 优先级：是否 TG 来源 > 标题相关度 > 最大集数。
            func isTelegram(_ r: ResourceSearch.Result) -> Bool {
                r.site.hasPrefix("telegram:")
            }
            let sorted = quark.sorted { a, b in
                let ta = isTelegram(a)
                let tb = isTelegram(b)
                if ta != tb { return ta }          // TG 来源优先
                let ra = TransferService.matchStrength(a.title, target: target) ?? 0
                let rb = TransferService.matchStrength(b.title, target: target) ?? 0
                if ra != rb { return ra > rb }
                return epOf(a) > epOf(b)
            }
            let excluded = quark.filter { r in
                guard TransferService.matches(r.title, target: target) != nil else { return false }
                guard expected > 0, let ep = Int(r.episodeTag) else { return false }
                return ep > expected
            }
            let fullest = quark.max { a, b in
                let ea = epOf(a)
                let eb = epOf(b)
                if ea != eb { return ea < eb }
                return a.score < b.score
            }
            return (quark.count, sorted, excluded, fullest?.url)
        }.value
        // 只接受当前这一批的计算结果，防止快速连续搜索时旧结果覆盖新的
        guard target == targetFolderName, snapshot.count == results.count else { return }
        cachedQuarkCount = derived.0
        cachedAllQuark = derived.1
        cachedExcluded = derived.2
        cachedFullestURL = derived.3
    }

    /// 选集那一行：四种保存方式（和详情页那套一致）
    private var episodePicker: some View {
        HStack(spacing: 6) {
            Image(systemName: "list.number").font(.system(size: 10.5)).foregroundStyle(.secondary)
            Text("保存方式").font(.system(size: 11, weight: .medium))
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
            }
            if pickMode != .all {
                TextField(pickPlaceholder, text: $pickText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 150)
                if let p = TransferService.EpisodePick.parse(mode: pickMode, text: pickText) {
                    Text(p.summary).font(.system(size: 10.5)).foregroundStyle(.green)
                } else {
                    Text("没写对：比如 200 或 200-289").font(.system(size: 10.5)).foregroundStyle(.orange)
                }
            } else {
                Text("缺哪集补哪集（全都要）").font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
            Spacer()
            if expectedEpisodes > 0 {
                Text("TMDB 记了 \(expectedEpisodes) 集").font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 2)
    }

    private var pickPlaceholder: String {
        switch pickMode {
        case .only: return "如 200 205 或 200,289"
        case .from: return "如 250"
        case .range: return "如 200-289"
        case .all: return ""
        }
    }

    private var episodePick: TransferService.EpisodePick? {
        TransferService.EpisodePick.parse(mode: pickMode, text: pickText)
    }

    private var footerTitle: String {
        if manualMode {
            return selectedURL == nil ? "先选一条链接" : "获取选中的这条"
        }
        if let p = episodePick, !p.wantsAll {
            return selectedURL == nil ? "全站搜索并保存（\(p.summary)）" : "获取到我的网盘（\(p.summary)）"
        }
        return selectedURL == nil ? "全站搜索并保存" : "获取到我的网盘"
    }

    private func versionCountText(for c: TmdbItem) -> String {
        let n = results.filter { $0.isQuark && TransferService.relevant($0, target: c.folderName) }.count
        return n == 0 ? "暂无夸克资源" : "夸克 \(n) 条可转存"
    }

    /// 顶部剧卡对应的平台条目（B 站 / 优酷）；旧版搜索页没有这一层，返回空
    private func lookupFor(_ c: TmdbItem) -> PlatformRank.Lookup? {
        lookupItems.first { "\($0.source.rawValue)-\($0.nativeId)" == c.id }
    }

    // MARK: - 版本（挑一条分享）

    private var versionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionTitle("推荐")
                Text(manualMode
                     ? "自己选：点一条链接，再点右下角「获取选中的这条」"
                     : "按 TMDB 记录的集数排好了，点右下角「获取到我的网盘」就用第一条")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                if !selectedStyle.isEmpty {
                    Text("已选：\(selectedStyle.prefix(24))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.green)
                        .lineLimit(1)
                }
                Button {
                    linkSheet = true
                } label: {
                    Label("全部 \(quarkCount) 条分享链接", systemImage: "list.bullet")
                        .font(.system(size: 11))
                }
                .controlSize(.small)
                .disabled(quarkCount == 0)
            }

            episodePicker
            gatherAllRow

            if quarkCount == 0 {
                Text("这个关键词没有夸克资源（别的网盘不能直接转存）")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            } else if orderedCandidates.isEmpty {
                Text("这几条不是「只讲《\(keyword)》」的分享。点上面的「全站搜刮」照样能在资源站里一条条刮出这部剧的集。")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 5) {
                    ForEach(Array(orderedCandidates.prefix(5).enumerated()), id: \.element.id) { idx, r in
                        versionRow(r, index: idx, backup: false)
                    }
                }
                let backups = Array(orderedCandidates.dropFirst(5).prefix(5))
                if !backups.isEmpty {
                    HStack(spacing: 6) {
                        Text("备选").font(.system(size: 11.5, weight: .semibold))
                        Text("中文标题对不上、或者集号超过 TMDB 记录的，点一下也能自己选")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }
                    .padding(.top, 4)
                    VStack(spacing: 5) {
                        ForEach(Array(backups.enumerated()), id: \.element.id) { idx, r in
                            versionRow(r, index: idx + 5, backup: true)
                        }
                    }
                }
            }

            excludedSection
        }
    }

    /// 「全站搜刮」：不选任何一条分享，直接在资源站的全部结果里一条条搜刮，
    /// 只存属于这部剧的集（合集包里别的剧一律不要）。
    private var gatherAllRow: some View {
        HStack(alignment: .center, spacing: 10) {
            Button {
                DistLog.write("tap-acquire-all")
                Task { await acquire(allSites: true) }
            } label: {
                HStack(spacing: 5) {
                    if busy && gatheringAll { ProgressView().controlSize(.mini) }
                    Image(systemName: "square.and.arrow.down.on.square")
                    Text("全站搜索并保存（不选链接，实时搜全部资源站与 TG 群）")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(busy ? 0.06 : 0.14)))
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .help("不选链接：实时搜全部资源站与 TG 群，按上面填的集数挑能覆盖的分享保存")
            Spacer()
            if !excludedCandidates.isEmpty {
                Text("已排除 \(excludedCandidates.count) 条（集号对不上）")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }

    /// 集号明显超过 TMDB 总集数的那些（同名短剧），单独列出来
    private var excludedSection: some View {
        Group {
            if !excludedCandidates.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("已排除（集号对不上）").font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.orange)
                        Text("标着第几百集、超过 TMDB 记录的总集数，多半是别的同名短剧")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }
                    ForEach(excludedCandidates.prefix(5)) { r in
                        HStack(spacing: 8) {
                            tag("集号超了", color: .orange)
                            Text(clean(r.title)).font(.system(size: 11)).lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("还是用这条") {
                                selectedURL = r.url
                                manualMode = true
                                Task { await acquire() }
                            }
                            .controlSize(.small)
                            .disabled(busy)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.06)))
                    }
                }
                .padding(.top, 6)
            }
        }
    }

    // MARK: - 动作

    /// 窗口里改关键词：交给内核那边重新搜，结果回来会刷新本窗口。
    private func fireSearch() {
        let kw = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return }
        busy = true
        status = "正在搜索《\(kw)》…"
        // 立刻进「搜索中」：清掉上一部的海报 / 简介 / 链接和追踪状态，
        // 不能等内核把新结果交回来才刷新（那中间会挂着上一部的旧内容）。
        candidates = []
        picked = nil
        pickedOverview = ""
        pickedLookup = nil
        lookupItems = []
        showAllCandidates = false
        expectedEpisodes = 0
        ranked = []
        doneTitle = ""
        trackNote = ""
        trackedKey = ""
        loadingCandidates = true
        center.rememberKeyword(kw)
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.local.AListHelper.searchKeyword"),
            object: kw, userInfo: nil, deliverImmediately: true
        )
    }

    private func loadCandidates(refresh: Bool = false) async {
        // 关键词是空的（刚打开资源中心）：什么都不认，也别弹窗
        guard !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if refresh {
            if let pick = ManualPickStore.take() {
                manualMode = true
                picked = pick.asSearchItem(overview: pick.overview)
                selectedURL = nil
                if !pick.overview.isEmpty || !pick.poster.isEmpty {
                    candidates = [pick]
                    loadingCandidates = false
                    activeKeyword = keyword
                    query = keyword
                    expectedEpisodes = 0
                    ranked = await TransferService.ranked(candidates: results,
                                                          title: pickTitle(pick),
                                                          haveEpisodes: [],
                                                          alreadySaved: [],
                                                          policy: .all)
                    // 默认高亮「集数最多、最全」的那条（用户要的「最全的那个」），
                    // 想换别的随时点一下就行。
                    manualTotal = await TransferService.expectedEpisodes(title: pickTitle(pick))
                    selectedURL = TransferService.fullestShare(candidates: results,
                                                               title: pickTitle(pick))?.url
                    status = "已自动选中集数最全的那条；想换别的点一下即可，再点右下角「获取选中的这条」"
                    return
                }
            } else {
                manualMode = false
            }
        }
        activeKeyword = keyword
        loadingCandidates = true
        query = keyword
        picked = nil
        doneTitle = ""
        status = ""
        busy = false
        defer { loadingCandidates = false }
        center.rememberKeyword(keyword)
        guard TmdbClient.hasAccess else {
            // 既没填 Key、也没打开公共 TMDB 通道：用 B 站 / 爱奇艺 / 优酷 按剧名直接查
            // 海报、简介、演员（用户只输入名字就行，不用选「剧集/电影/动漫」）。
            let hits = await PlatformRank.lookup(keyword: keyword, limit: 8)
            let sameName = hits.filter {
                TransferService.relevant(ResourceSearch.Result(title: $0.title), target: keyword)
            }
            let list = sameName.isEmpty ? hits : sameName
            lookupItems = list
            candidates = list.map { item(from: $0) }
            picked = candidates.first
            await refreshRanking()
            openPosterSheet()
            return
        }
        // TMDB 先出（用户要的就是「和推荐页一样、TMDB 元数据的海报」），
        // 再把 B 站 / 平台的条目并进来补「TMDB 还没有 / 译名不同」的剧。
        var tmdb: [TmdbItem] = []
        if let cached = TmdbClient.shared.cachedBest(keyword) {
            tmdb = [cached]
        } else {
            let list = await TmdbClient.shared.search(keyword)
            // 名字对得上的排前面（中文原题 / 中文译名 / 原名都算），
            // **其余 TMDB 结果不丢**：用户要「搜什么都有海报」，同名海外剧也能自己挑
            let filtered = list.filter { TransferService.relevant(ResourceSearch.Result(title: $0.name), target: keyword) }
            let rest = list.filter { t in !filtered.contains(where: { $0.id == t.id }) }
            tmdb = filtered + rest
            if let first = tmdb.first { TmdbClient.shared.storeCache(keyword, first) }
        }
        let merged = await mergeWithPlatforms(tmdb: tmdb, keyword: keyword)
        // 先把海报补全再上界面：不然会先看到一堆「film」占位图标再一张张变色
        let filled = await posterFilled(merged)
        candidates = filled
        picked = filled.first
        if filled.isEmpty {
            let tmdbState = TmdbClient.hasAccess ? TmdbClient.healthText : "没填 TMDB Key"
            emptyReason = "《\(keyword)》没出海报：TMDB「\(tmdbState)」，B 站 / 爱奇艺 / 优酷 也没对上这部剧。" +
                          "下面照样能按关键词把资源存进网盘（海报只是没有元数据）。"
            status = emptyReason
        } else {
            emptyReason = ""
        }
        await refreshRanking()
        openPosterSheet()
    }

    /// TMDB 条目 + B 站 / 平台条目：同一个剧只留一条（TMDB 那条优先，海报是 TMDB 的）。
    ///
    /// 用户的原话：「推荐页的海报也是 TMDB 元数据，那搜索出来是不是也能显示所有收录 TMDB 的剧的海报」。
    /// 能——但前提是别只靠一条路径：TMDB 中文名没对上、或者剧是国产冷门的，
    /// 就由 B 站（官方的海报 / 简介 / 声优）补上，界面上照样是海报详情。
    private func mergeWithPlatforms(tmdb: [TmdbItem], keyword: String) async -> [TmdbItem] {
        var out = tmdb
        let hits = await PlatformRank.lookup(keyword: keyword, limit: 8)
        lookupItems = hits
        for h in hits {
            let name = h.title
            // 去重要严一点：`遮天 年番2`、`遮天 动画版` 和 TMDB 的 `遮天` 是两个条目，
            // 以前用「包含」判断就被吃掉了 —— 用户要的是能挑到「动漫/真人版/年番」各种版本。
            let nk = ShareRules.key(name)
            let dup = out.contains { t in
                let tk = ShareRules.key(t.name)
                return tk == nk || (tk + "动画版") == nk || (nk + "动画版") == tk
            }
            if dup { continue }
            // 同一个名字的几个不同条目（TMDB 上「遮天」就有 2023 年番、2025 电影、2026 版三条），
            // 用户在候选墙里要能一眼看出来是哪一版：年份 + 类型都显示出来。
            out.append(item(from: h))
        }
        // 同一部的多个「年番 / 季」：资源站的分享是按番发的（`遮天 年番2 第12集`），
        // 存到网盘要按番分目录，不能全塞进同一个「遮天」里
        return out
    }

    /// 每条候选都保证有海报：TMDB 条目没有 `poster_path` 的，去 `/images` 挑一张
    /// （中文海报优先）；再没有就问 B 站借一张。
    private func backfillPosters() async {
        let filled = await posterFilled(candidates)
        candidates = filled
    }

    private func posterFilled(_ list: [TmdbItem]) async -> [TmdbItem] {
        var candidates = list
        for (i, c) in candidates.enumerated() where c.poster.isEmpty {
            // 「不是这部？换一个」那排海报也要每张都有图（以前只有主卡补，
            // 用户看到一排黑块，认不出哪个是动漫版、哪个是真人版）。
            guard i < 24 else { break }
            if let id = tmdbIdOf(c) {
                let better = await TmdbClient.shared.bestPoster(id: id, kind: c.kind, fallback: "")
                if !better.isEmpty { candidates[i].poster = better; continue }
            }
            if let hit = await AnimePoster.searchAll(keyword: c.name).first, !hit.cover.isEmpty {
                candidates[i].poster = hit.cover
            }
        }
        return candidates
    }

    /// 平台条目（B 站 / 爱奇艺 / 优酷）→ 顶部剧卡用的数据
    private func item(from l: PlatformRank.Lookup) -> TmdbItem {
        var t = TmdbItem()
        t.id = "\(l.source.rawValue)-\(l.nativeId.isEmpty ? l.title : l.nativeId)"
        t.name = l.title
        t.year = l.year
        t.poster = l.cover
        t.overview = l.overview
        t.rating = l.score
        t.kind = l.kind == "电影" ? "movie" : "tv"
        t.originalName = l.cast
        return t
    }

    /// 取 TMDB 总集数 → 给每条分享打分排序。
    /// 用户反馈「280 集是推荐、289 集是备选」，就是因为之前没拿元数据核对集数。
    private func refreshRanking() async {
        let target = targetFolderName
        expectedEpisodes = await TransferService.expectedEpisodes(title: target)
        ranked = await TransferService.ranked(candidates: results,
                                              title: target,
                                              haveEpisodes: [],
                                              alreadySaved: [],
                                              policy: .all)
        // 总集数出来了：排除列表（集号超过 TMDB 的）要跟着重算
        await rebuildDerivedData()
    }

    /// 集数最多的那条分享（用于列表里标「集数最多」）—— 结果变化时算一次并缓存
    private var fullestURL: String? { cachedFullestURL }

    private func pickTitle(_ it: TmdbItem) -> String {
        it.year.isEmpty ? it.name : "\(it.name) (\(it.year))"
    }

    /// `allSites` = 点了「全站搜刮」：**不锁定任何一条分享**，
    /// 把 4 个资源站的全部结果（合集包除外）交给转存服务，一条条刮出这部剧的集。
    /// 以前只有「用第一条 / 用选中的那条」两个入口，第一条往往就是合集包 ——
    /// 用户说的「我不要集合包，搜什么是什么」指的就是这件事。
    /// 按用户选的模式匹配 TMDB 条目（只影响海报/ID，绝不改分类）：
    /// 选「剧集」时若海报落在同名电影，换成同名剧集条目；
    /// 选「电影」时若海报落在同名剧集，换成同名电影条目。
    private func resolvedPickedForSave() async -> TmdbItem? {
        guard let p = picked else { return nil }
        let wantMovie = (mediaFolder == .movie)
        guard (wantMovie && p.kind != "movie") || (!wantMovie && p.kind == "movie") else { return p }
        func norm(_ s: String) -> String {
            s.replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "：", with: "")
                .replacingOccurrences(of: ":", with: "")
                .lowercased()
        }
        let want = norm(p.name)
        let kind = wantMovie ? "movie" : "tv"
        if let alt = candidates.first(where: { $0.kind == kind && (norm($0.name) == want || norm($0.originalName) == want) }) {
            picked = alt
            return alt
        }
        let hits = await TmdbClient.shared.search(p.name, kind: kind)
        if let alt = hits.first(where: { norm($0.name) == want || norm($0.originalName) == want }) {
            picked = alt
            return alt
        }
        return p
    }

    /// 用户填的目标集号（只存这几集 / 从第几集起 / 区间上界），用来决定全站重搜时带哪些关键词。
    private var targetEpisodeForSearch: Int? {
        guard let p = episodePick, !p.wantsAll else { return nil }
        return p.requestedEpisodes().max()
    }

    /// 这条分享能提供的最大集号：标题写了用标题，没写就用实测值。
    private func effectiveMaxEpisode(_ r: ResourceSearch.Result) -> Int {
        max(ResourceSearch.Result.maxEpisode(in: r.title), probedEpisodes[r.url] ?? 0)
    }

    /// 外层标题没标集数的链接太多，程序和用户都看不出它到底有几集。
    /// 后台并发打开前若干条分享，把实测到的最大集号补到列表与排序依据里。
    private func probeMissingEpisodes(_ list: [ResourceSearch.Result], limit: Int = 40) async {
        guard center.isQuarkConnected, probeGeneration != probedGeneration else { return }
        let targets = Array(list.filter {
            ResourceSearch.Result.maxEpisode(in: $0.title) == 0 && probedEpisodes[$0.url] == nil
        }.prefix(limit))
        guard !targets.isEmpty else {
            probedGeneration = probeGeneration
            return
        }
        await withTaskGroup(of: (String, Int?).self) { group in
            var inflight = 0
            for r in targets {
                if inflight >= 6, let done = await group.next() {
                    if let ep = done.1 {
                        await MainActor.run { probedEpisodes[done.0] = ep }
                    }
                    inflight -= 1
                }
                inflight += 1
                group.addTask { (r.url, await TransferService.probeMaxEpisode(url: r.url)) }
            }
            for await done in group {
                if let ep = done.1 {
                    await MainActor.run { probedEpisodes[done.0] = ep }
                }
            }
        }
        DistLog.write("probe-missing-episodes done=\(probedEpisodes.count)")
        probedGeneration = probeGeneration
        rankNonce &+= 1
    }

    /// 「全站搜索并保存」：不选任何链接，按剧名 + 目标集数实时重搜所有站点与 TG 群。
    /// 以前这里只在窗口打开时那批旧结果里挑（遮天只到 182 集），
    /// 现在每次点都会真正走一遍全站搜索，把新收录的分享带进来。
    private func freshWholeSiteSearch(targetEpisode: Int?) async -> [ResourceSearch.Result] {
        let base = activeKeyword.isEmpty ? keyword : activeKeyword
        let show = targetFolderName
        var keywords: [String] = []
        for kw in [base, show] where !kw.isEmpty && !keywords.contains(kw) { keywords.append(kw) }
        if let n = targetEpisode, n > 0, !show.isEmpty {
            for kw in ["\(show) \(n)集", "\(show) 更新至\(n)集"]
                where !keywords.contains(kw) { keywords.append(kw) }
        }
        var seen = Set<String>()
        var all: [ResourceSearch.Result] = []
        await withTaskGroup(of: [ResourceSearch.Result].self) { group in
            for kw in keywords {
                group.addTask { await ResourceSearch.search(kw) }
            }
            for await batch in group {
                for r in batch where r.isQuark && seen.insert(r.url).inserted {
                    all.append(r)
                }
            }
        }
        return all.sorted { $0.datetime > $1.datetime }
    }

    private func acquire(allSites: Bool = false) async {
        busy = true
        gatheringAll = allSites
        status = allSites ? "正在从 4 个资源站的全部结果里搜刮《\(targetFolderName)》…" : "正在搜索资源并挑版本…"
        defer { busy = false; gatheringAll = false }

        let showTitle = targetFolderName
        let effectivePicked = await resolvedPickedForSave()
        // 分类完全按用户选的模式走：选电影就按电影规则存，选剧集就按剧集规则存。
        // TMDB 只提供海报与 ID，绝不反过来改分类。
        let targetFolder: ResourceCenter.MediaFolder = mediaFolder
        let merged = center.addWatch(.init(title: showTitle,
                                           keyword: activeKeyword.isEmpty ? keyword : activeKeyword,
                                           folder: targetFolder.rawValue,
                                           poster: effectivePicked?.poster ?? "",
                                           isMovie: targetFolder == .movie,
                                           folderWasLearned: true))
        let watchId = merged.id

        // 没登录夸克就没法转存，先把话说清楚，别让人等一圈回来才看到失败。
        guard center.isQuarkConnected else {
            status = "已记下《\(showTitle)》，但还没连接夸克网盘。点右上角「先去连接夸克」扫码后，再点一次「获取到我的网盘」。"
            return
        }

        // 资源不够再补一次（内核交过来的结果可能只有一部分）
        let wantEpisode = targetEpisodeForSearch
        // 不选链接 + 填了集数，或明确点了「全站搜索并保存」→ 实时全站重搜
        let wholeSite = allSites || (selectedURL == nil && !manualMode && wantEpisode != nil)
        var pool: [ResourceSearch.Result] = []
        if wholeSite {
            probeGeneration &+= 1
            status = wantEpisode.map { "正在全站搜索《\(showTitle)》第 \($0) 集…" }
                ?? "正在全站搜索《\(showTitle)》…"
            let fresh = await freshWholeSiteSearch(targetEpisode: wantEpisode)
            // 外层标题没写集数的，打开分享实测，避免真有目标集的分享被埋没
            if wantEpisode != nil {
                await probeMissingEpisodes(fresh)
            }
            var seen = Set<String>()
            let merged = (fresh + results.filter(\.isQuark)).filter { seen.insert($0.url).inserted }
            // 覆盖目标集数的分享排最前，先试它们；其余留着兜底
            if let n = wantEpisode, n > 0 {
                pool = merged.sorted { a, b in
                    let ca = effectiveMaxEpisode(a) >= n
                    let cb = effectiveMaxEpisode(b) >= n
                    if ca != cb { return ca }
                    return a.datetime > b.datetime
                }
            } else {
                pool = merged
            }
            selectedURL = nil
            let covering = wantEpisode.map { n in pool.filter { effectiveMaxEpisode($0) >= n }.count } ?? 0
            DistLog.write("whole-site-search 《\(showTitle)》 fresh=\(fresh.count) merged=\(pool.count) covering=\(covering) want=\(wantEpisode ?? 0)")
            // 全站搜遍了还是没有目标集：直接给明确提示，别让人干等或误以为没反应
            if let n = wantEpisode, n > 0, covering == 0 {
                let highest = pool.map { effectiveMaxEpisode($0) }.max() ?? 0
                let msg = highest > 0
                    ? "全站搜了 \(pool.count) 条资源（含全部资源站和 TG 群），最高只到第 \(highest) 集，没有第 \(n) 集，这次一集都没存。可以换个关键词再搜，或等以后新分享出来后由巡检自动补齐。"
                    : "全站搜了 \(pool.count) 条资源，但读不到可用的集数（链接可能已失效），没有第 \(n) 集，这次一集都没存。可以换个关键词再搜。"
                status = msg
                noEpisodeNotice = msg
                DistLog.write("no-episode-notice 《\(showTitle)》 want=\(n) highest=\(highest) pool=\(pool.count)")
                return
            }
        } else if let sel = selectedURL, let chosen = results.first(where: { $0.url == sel }) {
            // 手选了就照着这条来（仍然会走「只挑这部剧的文件」的过滤）
            pool = [chosen]
        }
        if pool.isEmpty {
            // 推荐位没筛出东西（标题全对不上/集数全超）也照样让用户能点：
            // 退回全部夸克结果，由转存服务自己挑。
            pool = results.filter(\.isQuark)
        }
        if pool.isEmpty {
            pool = await ResourceSearch.search(activeKeyword).filter(\.isQuark)
        }
        // 目录名用 TMDB 正式名（`剧名 (年份) {tmdb-id}`），存进来就是对的。
        // 分类只认 TMDB 判定的类型：电影进「电影」，剧集/动漫进「剧集」——
        // 以前这里用的是界面底部那个开关（mediaFolder），和 TMDB 判定不一致时就会存错目录。
        // 用户的原则：海报就是 TMDB 元数据，剧名/年份/ID 直接取海报那一条，
        // 不要再去分析中文英文符号。票选中的条目优先，其次用剧名去 TMDB 对。
        let official: String
        if let p = effectivePicked, let id = tmdbIdOf(p), !p.name.isEmpty {
            let base = p.year.isEmpty ? p.name : "\(p.name) (\(p.year))"
            official = "\(base) {tmdb-\(id)}"
        } else {
            let r = await center.resolvedFolderName(showTitle, kind: targetFolder == .movie)
            official = r.isEmpty ? showTitle : r
        }
        let destTitle = official
        let coverInfo: String
        if wholeSite, let n = wantEpisode, n > 0 {
            let c = pool.filter { effectiveMaxEpisode($0) >= n }.count
            coverInfo = "（其中 \(c) 条覆盖第 \(n) 集）"
        } else {
            coverInfo = ""
        }
        status = "找到 \(pool.count) 条夸克资源\(coverInfo)，正在转存到 \(targetFolder.rawValue)/\(destTitle)…"

        let pick = episodePick
        if let pick, !pick.wantsAll {
            status = "只存\(pick.summary)，正在从 \(pool.count) 条分享里挑有这几集的那条…"
        }
        let outcome = await TransferService.acquire(candidates: pool,
                                                    title: destTitle,
                                                    folder: targetFolder,
                                                    watchId: watchId,
                                                    policy: .all,
                                                    center: center,
                                                    pick: pick)
        status = outcome.message
        // 标称覆盖目标集的分享全打不开 / 里面不是这部剧 → 明确告诉用户「没有」，
        // 不让人对着一句莫名其妙的失败原因发呆，也不能报「已经存进网盘」。
        var missedTarget = false
        if wholeSite, let n = wantEpisode, n > 0,
           !outcome.addedEpisodes.contains(n), !outcome.allEpisodes.contains(n) {
            missedTarget = true
            let coveringCount = pool.filter { effectiveMaxEpisode($0) >= n }.count
            let highest = pool.map { effectiveMaxEpisode($0) }.max() ?? 0
            let msg = "全站搜了 \(pool.count) 条资源（其中 \(coveringCount) 条标称到第 \(n) 集，实测最高第 \(highest) 集），但能打开的分享里都没有《\(showTitle)》第 \(n) 集，这次一集都没存。原因：\(outcome.message) 可以换个关键词再搜，或等以后新分享出来后由巡检自动补齐。"
            status = msg
            noEpisodeNotice = msg
            DistLog.write("no-episode-notice-after-acquire 《\(showTitle)》 want=\(n) highest=\(highest) msg=\(outcome.message)")
        }
        // 电影刚存进来的可能是好几个版本：立刻整理成「一部片一个文件（留最大的）」，
        // 不然用户就只看到 5 个不同画质的 Batman 躺在目录里。
        // 剧集/动漫的整理已经由 acquire 内部做完了（organizeAfterTransfer），
        // 这里电影再补一次，结果用 doneRename 记下来决定要不要推送。
        var doneRename = outcome.renamed
        let renameEnabledGlobal = (UserDefaults(suiteName: "com.local.AListHelper") ?? .standard)
            .object(forKey: "rc.watch.renameTogether") as? Bool ?? true
        if outcome.ok, targetFolder == .movie, renameEnabledGlobal {
            let fixed = await TimedRename.organize(folder: .movie, currentName: destTitle,
                                                   username: UserDefaults(suiteName: "com.local.AListHelper")?.string(forKey: "lastKnownAdminUsername") ?? "admin",
                                                   password: UserDefaults(suiteName: "com.local.AListHelper")?.string(forKey: "lastKnownAdminPassword") ?? "admin")
            if !fixed.isEmpty { status += "；" + fixed.replacingOccurrences(of: "\n", with: " / ") }
            // 电影这条整理失败时 fixed 里会是「目录不存在/读取失败」之类
            doneRename = !(fixed.contains("目录不存在") || fixed.contains("读取失败") || fixed.contains("失败："))
        }
        // 单选链接 / 手动选集失败时，以前只把 outcome.message 写到底部状态行，
        // 进度圈一闪就消失、也没有弹窗，用户看到的就是「闪一下没反应」。
        // 现在任何失败都弹明确提示，并给一键全站搜索兜底。
        if !outcome.ok && !missedTarget {
            let msg = "\(outcome.message) 这次一集都没存。可以点「全站搜索并保存」让程序从全部资源站和 TG 群自动挑，或换一条链接再试。"
            status = msg
            noEpisodeNotice = msg
            DistLog.write("acquire-ui-fail 《\(showTitle)》 wholeSite=\(wholeSite) pool=\(pool.count) msg=\(outcome.message)")
        }
        if outcome.ok && !missedTarget {
            doneTitle = outcome.organizedAs.isEmpty ? destTitle : outcome.organizedAs
            let savedLink = outcome.usedURL.isEmpty ? (selectedURL ?? "") : outcome.usedURL
            center.updateWatch(id: watchId) {
                $0.title = destTitle
                if !savedLink.isEmpty { $0.lastShareURL = savedLink }
            }
            selectedURL = nil
            // 存完停在图1 那个页面（手动 / 选集都看得见），别把人又弹回海报详情
            manualMode = true
            posterOpen = nil
            WatchScheduler.shared.startIfEnabled()
            // 成功了要明确提示：弹窗 + Bark（配了 key 才会发）
            successInfo = outcome
            showSuccess = true
            // 改名全部做完才推送（用户的要求：全完事了再推送）
            if doneRename {
                Bark.push(title: "《\(destTitle)》已存进网盘", body: TransferService.successSummary(outcome))
            } else {
                Bark.push(title: "《\(destTitle)》已存进网盘（改名待补）",
                          body: TransferService.successSummary(outcome) + "\n⚠️ 改名没完成，下次巡检会再试")
                TimedScheduler.shared.log("《\(destTitle)》改名未完成，推送已注明")
            }
        }
    }

    // MARK: - 小组件

    // MARK: - 状态 / 底部 / 全部链接

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !doneTitle.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    Text("已收进网盘并整理成：\(doneTitle)")
                        .font(.system(size: 12, weight: .medium))
                    Text("以后新集会自动补齐并推送通知")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if !status.isEmpty {
                Text(status)
                    .font(.system(size: 11.5))
                    .foregroundStyle(busy ? .secondary : .primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Picker("", selection: $folderPicker) {
                ForEach(ResourceCenter.MediaFolder.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)
            Text("存到：\(mediaFolder.rawValue)/\(officialTargetName)")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)

            Spacer()
            Button {
                DistLog.write("tap-acquire-all-footer")
                Task { await acquire(allSites: true) }
            } label: {
                Label("全站搜索并保存", systemImage: "square.and.arrow.down.on.square")
            }
            .controlSize(.large)
            .disabled(busy)
            .help("不选链接：实时搜全部资源站与 TG 群，按上面填的集数挑能覆盖的分享保存")
            Button(footerTitle) {
                DistLog.write("tap-acquire")
                Task { await acquire(allSites: selectedURL == nil && !manualMode) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(busy || quarkCount == 0 || (manualMode && selectedURL == nil))
            .overlay(alignment: .leading) {
                if busy { ProgressView().controlSize(.small).padding(.leading, 8) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// 这一部会存成的目录名：先看 TMDB（带 {tmdb-id}），再退回 `剧名 (年份)`
    private func folderLabel(for c: TmdbItem) -> String {
        if picked?.id == c.id || picked == nil, !officialFolder.isEmpty { return officialFolder }
        return c.folderName
    }

    private var officialTargetName: String {
        if !officialFolder.isEmpty { return officialFolder }
        return targetFolderName
    }

    private var targetFolderName: String {
        if let p = picked { return p.folderName }
        let name = activeKeyword.isEmpty ? keyword : activeKeyword
        return TransferService.normalizeShowFolder(name)
    }

    private var linkList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("全部夸克分享（\(quarkCount) 条）").font(.headline)
                Spacer()
                Button("关闭") { linkSheet = false }
                    .keyboardShortcut(.escape)
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(allQuark) { r in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(clean(r.title)).font(.system(size: 11.5)).lineLimit(2)
                                HStack(spacing: 6) {
                                    if !r.episodeTag.isEmpty { tag("第 \(r.episodeTag) 集", color: .green) }
                                    if !r.passcode.isEmpty { tag("码 \(r.passcode)", color: .orange) }
                                    if !r.datetime.isEmpty {
                                        Text(String(r.datetime.prefix(10)))
                                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            Spacer()
                            Button {
                                selectedURL = r.url
                                manualMode = true
                                linkSheet = false
                                Task { await acquire() }
                            } label: {
                                Label("转存", systemImage: "tray.and.arrow.down")
                            }
                            .controlSize(.small)
                            .disabled(busy || !center.isQuarkConnected)
                            .help("把这条分享转存进《\(targetFolderName)》（仍会只挑这部剧、按选集过滤）")
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(r.url, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .controlSize(.small)
                            .help("复制分享链接")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        Divider()
                    }
                }
            }
        }
        .frame(width: 720, height: 520)
    }

    private func sectionTitle(_ t: String) -> some View {
        Text(t).font(.system(size: 12.5, weight: .semibold))
    }

    private func poster(url: String, width: CGFloat?, height: CGFloat) -> some View {
        AsyncImage(url: URL(string: url)) { phase in
            switch phase {
            case .success(let img): img.resizable().aspectRatio(contentMode: .fill)
            default:
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.12))
                    .overlay(Image(systemName: "film").foregroundStyle(.tertiary))
            }
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.15)))
            .foregroundStyle(color)
    }

    private func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "🗄", with: "")
            .replacingOccurrences(of: "🎬", with: "")
            .replacingOccurrences(of: "📺", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 海报详情弹窗的「要弹哪一部」：有剧才弹，没有就是 nil（不弹空窗）
struct PosterTarget: Identifiable {
    let item: TmdbItem
    var id: String { item.id }
}

extension Notification.Name {
    /// 请求外壳打开资源中心（设置页）
    static let rcOpenResourceCenter = Notification.Name("rc.openResourceCenter")
}

/// 读内核交过来的结果文件。
enum SearchResultsLoader {
    struct Payload {
        var keyword: String
        var folder: String
        var results: [ResourceSearch.Result]
    }

    static func load(path: String) -> Payload? {
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let keyword = (root["keyword"] as? String) ?? ""
        let folder = (root["folder"] as? String) ?? "剧集"
        let raw = (root["results"] as? [[String: Any]]) ?? []
        let items: [ResourceSearch.Result] = raw.map { d in
            ResourceSearch.Result(
                provider: (d["provider"] as? String) ?? "",
                url: (d["url"] as? String) ?? "",
                passcode: (d["passcode"] as? String) ?? "",
                title: (d["title"] as? String) ?? "",
                datetime: (d["datetime"] as? String) ?? "",
                site: (d["site"] as? String) ?? ""
            )
        }
        return Payload(keyword: keyword, folder: folder, results: items)
    }
}

/// 用户在搜索框里换了名字 → 立刻进「搜索中」状态。
/// 之前是等内核把新结果交回来才刷新，这段时间界面上还挂着上一部的海报和链接，
/// 看起来就像「搜索以后先跳到图1那种空的页面，转一会儿才到结果」。
struct CancelSearchWhenKeywordChanges: ViewModifier {
    let keyword: String
    let action: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.onChange(of: keyword) { action() }
        } else {
            content.onChange(of: keyword) { _ in action() }
        }
    }
}
