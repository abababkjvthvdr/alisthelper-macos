import Foundation

/// 国内动漫「多平台合并」：B 站 + 腾讯视频 + 爱奇艺 + 优酷。
///
/// 四家都已经换成「首屏一个请求就给一页 JSON」的公开接口，不需要 Cookie、不需要签名：
///
/// | 平台 | 请求 | 关键参数 | 拿到的海报信息 |
/// | --- | --- | --- | --- |
/// | B 站 | `GET api.bilibili.com/pgc/web/rank/list` | `season_type=4`（国创） | 竖版海报 / 更新至第 N 话 / 评分 |
/// | 腾讯 | `POST pbaccess.video.qq.com/trpc.vector_layout.page_view.PageService/getPage` | body `page_id=100119`（动漫频道） | 竖版海报 / 更新至 N 集 / 首播年份 |
/// | 爱奇艺 | `GET mesh.if.iqiyi.com/portal/lw/v5/channel/cartoon` | `rank_list_1` 热播榜（2 飙升 / 5 日漫 / 6 国漫） | 竖版海报 / 评分 / 首播年份 / 简介 |
/// | 优酷 | `GET www.youku.com/ku/webcomic` | HTML 里的 `window.__INITIAL_DATA__` | 竖版海报 / 更新至 N 话 / 简介 |
///
/// 合并规则：
/// * 四家**并发**拉，谁先回来都不影响别人；某一家挂了（改版 / 断网）只是少它的几张卡。
/// * 按剧名归一化后去重（同名取平台顺序靠前的，海报质量更稳定）。
/// * 「热度」排序 = 按平台轮转（B1 腾讯1 爱奇艺1 优酷1 B2 腾讯2 …），四家都能露脸；
///   其它排序（评分 / 更新时间 / 上映时间）按对应字段排。
/// * 儿童向（喜羊羊 / 猪猪侠…）和 B 站「中配版 / 日语版」这类重复条目剔掉。
enum PlatformRank {

    enum Source: String, CaseIterable {
        case bilibili = "B 站"
        case tencent = "腾讯视频"
        case iqiyi = "爱奇艺"
        case youku = "优酷"
    }

    /// 合并后的卡片数据（字段和推荐页 `HotItem` 一一对应，少什么就留空）
    struct Item: Hashable {
        var source: Source = .bilibili
        var title: String = ""
        var cover: String = ""
        var year: String = ""
        var score: Double = 0
        /// 「更新至第199话」这类文字，推荐页直接当「最近更新」显示
        var episodeHint: String = ""
        var overview: String = ""
        /// 该平台内部的排名（1 = 第一），轮转排序和卡片角标都用
        var rankInSource: Int = 0
        /// 平台侧 id：B 站 = season_id，腾讯 = cid，爱奇艺 = album_id，优酷 = showId
        var nativeId: String = ""
        /// 卡片 id 里那段数字（用标题兜底，保证不会出现空 id）
        var sourceId: String = ""
        /// 分类：动漫 / 电影 / 剧集（各平台自己标的）
        var category: String = "动漫"
        /// 是否出现在「正在热播 / 榜单前列」模块里（推荐页合并时只用这些）
        var inRank: Bool = true
        var detailURL: String = ""

        /// 归一化剧名：去掉「中配版 / 日语版」后缀、全半角统一、去空白和标点，用来跨平台去重
        var normalizedTitle: String {
            var s = title
            for suffix in [" 中配版", " 日语版", " 国语版", " 普通话版"] where s.hasSuffix(suffix) {
                s.removeLast(suffix.count)
            }
            let half = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
            let drop = CharacterSet.whitespacesAndNewlines
                .union(.punctuationCharacters)
                .union(.symbols)
            return String(String.UnicodeScalarView(half.unicodeScalars.filter { !drop.contains($0) }))
                .lowercased()
        }

        /// 转成推荐页统一卡片（`bili-` 前缀、season_id 等字段和 B 站条目保持一致，
        /// 详情页 / 追踪 / 集数查询全都不用改）
        func toHotItem() -> ResourceSearch.HotItem {
            let biliId = Int(nativeId) ?? 0
            let isBili = source == .bilibili
            return ResourceSearch.HotItem(
                // id 统一用「数字-id」：`bili-` 前缀给 B 站（详情 / 声优 / 集数都认它），
                // 腾讯 / 爱奇艺 / 优酷 用纯数字 + `biliPlatform` 标出处，避免 id 里混中文
                id: isBili ? "bili-\(biliId)-tv" : (sourceId.isEmpty ? title : sourceId),
                title: title, cover: cover, year: year, type: category,
                score: score, updated: episodeHint, overview: overview,
                tmdbKind: "tv",
                biliSeasonId: isBili ? biliId : 0,
                totalEpisodes: 0,
                biliPlatform: isBili ? "" : source.rawValue)
        }
    }

    // MARK: - 腾讯视频

    /// 频道 id（v.qq.com/channel/xxx 页面里的 `window.__channel_id__`）
    /// 动漫 100119 / 电视剧 100113 / 电影 100173
    /// 注意电影频道是 100173（不是 100109，那个是综艺）
    static let tencentChannels: [String: String] = ["动漫": "100119", "剧集": "100113", "电影": "100173"]

    /// 腾讯某个频道页（首页就是这一个 POST 拉回来的）：`getPage` → `data.CardList[]`
    ///
    /// 书架卡片 `pc_shelves` 每张的 params：
    ///   title / cid / image_url_vertical（竖版海报）/ episode_updated（更新至25集）
    ///   publish_date（首播）/ epsode_pubtime（最近更新）/ main_genre（爱情/玄幻…）
    ///   marklabel_0_prime_text（限免中 / VIP / 独播）
    /// 只保留「有更新集数或上线标签」的剧集卡，频道页里「剧名|本期看点」的动态卡不算。
    static func tencent(channel: String = "动漫", session: URLSession = .shared) async -> [Item] {
        let cid = tencentChannels[channel] ?? channel
        guard let url = URL(string:
            "https://pbaccess.video.qq.com/trpc.vector_layout.page_view.PageService/getPage"
            + "?video_appid=3000010&vversion_platform=2") else { return [] }
        let body: [String: Any] = [
            "page_params": [
                "page_type": "channel", "page_id": cid, "scene": "channel",
                "new_mark_label_enabled": "1", "vl_to_mvl": "", "ad_exp_ids": "", "ams_cookies": "",
                "ad_trans_data": "{\"ad_request_id\":\"alisthelper\",\"game_sessions\":[]}",
                "skip_privacy_types": "0", "support_click_scan": "1",
            ],
            "page_bypass_params": [
                "params": ["platform_id": "2", "caller_id": "3000010", "data_mode": "default",
                           "user_mode": "default", "specified_strategy": "", "page_type": "channel",
                           "page_id": cid, "scene": "channel",
                           "new_mark_label_enabled": "1"],
                "scene": "channel", "app_version": "", "abtest_bypass_id": "",
            ],
            "page_context": NSNull(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return [] }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://v.qq.com/", forHTTPHeaderField: "Origin")
        req.setValue("https://v.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (raw, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let d = root["data"] as? [String: Any],
              let cards = d["CardList"] as? [[String: Any]] else { return [] }

        // 频道页里「更多」类卡片顺序不可靠：只看有 shelves 的那几块（首屏 + 热播书架）
        var out: [Item] = []
        // 腾讯频道页首屏那几块（轮播 / 热播书架 / 分类横条）在 CardList 的前 3 张；
        // 再往后是运营位 / 广告 / 更多入口，不参与排名
        for (cardIndex, card) in cards.enumerated() {
            let isRankModule = cardIndex < 3
            guard let children = card["children_list"] as? [String: Any] else { continue }
            for child in children.values {
                guard let child = child as? [String: Any],
                      let list = child["cards"] as? [[String: Any]] else { continue }
                for c in list {
                    guard let p = c["params"] as? [String: Any],
                          let title = (p["title"] as? String)?.trimmingCharacters(in: .whitespaces),
                          !title.isEmpty,
                          let cidValue = p["cid"] as? String else { continue }
                    let vertical = https((p["image_url_vertical"] as? String) ?? "")
                    let banner = https((p["pic_498x280"] as? String) ?? (p["image_url"] as? String) ?? "")
                    guard !vertical.isEmpty || !banner.isEmpty else { continue }
                    let hint = (p["episode_updated"] as? String)
                        ?? (p["marklabel_1_prime_text"] as? String)
                        ?? (p["marklabel_0_prime_text"] as? String) ?? ""
                    // 电影没有「更新至 N 集」：要求有首播日期 + 竖版海报（电影频道里那些
                    // 「剧名|本期看点」动态卡既没日期也没竖版图，会被挡掉）
                    let hasDate = !((p["publish_date"] as? String) ?? "").isEmpty
                    guard !hint.isEmpty || (channel == "电影" && hasDate && !vertical.isEmpty) else { continue }
                    if channel == "电影" {
                        let genre = (p["main_genre"] as? String) ?? ""
                        if genre.contains("综艺") || genre.contains("真人秀") { continue }
                    }
                    // 类型标签（爱情 / 玄幻 / 喜剧…）拼进简介末尾，详情页能看见
                    let genres = (p["main_genre"] as? String) ?? ""
                    out.append(Item(source: .tencent, title: stripPointHighlight(title),
                                    cover: vertical.isEmpty ? banner : vertical,
                                    year: String(((p["publish_date"] as? String) ?? "").prefix(4)),
                                    score: 0, episodeHint: hint,
                                    overview: genres,
                                    rankInSource: out.count + 1, nativeId: cidValue, sourceId: cidValue,
                                    category: channel, inRank: isRankModule,
                                    detailURL: "https://v.qq.com/x/cover/\(cidValue).html"))
                }
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.nativeId).inserted }
    }

    /// 腾讯卡片标题偶尔带「剧名|本期看点」的动态写法，只留剧名
    private static func stripPointHighlight(_ t: String) -> String {
        guard let bar = t.firstIndex(of: "|") else { return t }
        return String(t[..<bar]).trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 爱奇艺

    /// `block`：`rank_list_1` 热播榜 / 2 飙升 / 3 免费 / 4 期待 / 5 日漫 / 6 国漫 / 7 必看
    static func iqiyi(block: Int = 1, channel: String = "动漫", session: URLSession = .shared) async -> [Item] {
        // 爱奇艺频道 slug：动漫 cartoon / 电视剧 tv / 电影 film
        let slug = ["动漫": "cartoon", "剧集": "tv", "电影": "film"][channel] ?? "cartoon"
        guard let url = URL(string: "https://mesh.if.iqiyi.com/portal/lw/v5/channel/\(slug)") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.iqiyi.com/dongman/", forHTTPHeaderField: "Referer")
        guard let (raw, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let items = root["items"] as? [[String: Any]] else { return [] }
        let wanted = "rank_list_\(block)"
        for item in items {
            guard let videos = item["video"] as? [[String: Any]] else { continue }
            for v in videos where (v["block_id"] as? String) == wanted || (v["block_id"] as? String) == "rank_list_1" {
                guard (v["block_id"] as? String) == wanted,
                      let list = v["data"] as? [[String: Any]] else { continue }
                return list.enumerated().compactMap { idx, x -> Item? in
                    let rawTitle: String = (x["title"] as? String) ?? (x["display_name"] as? String) ?? ""
                    let title = rawTitle.trimmingCharacters(in: .whitespaces)
                    guard !title.isEmpty else { return nil }
                    let rawPoster: String = (x["image_url_normal"] as? String) ?? (x["image_cover"] as? String) ?? ""
                    let poster = https(rawPoster)
                    guard !poster.isEmpty else { return nil }
                    let scoreText: String = (x["sns_score"] as? String) ?? ""
                    let showDate: String = (x["showDate"] as? String) ?? ""
                    let overview: String = (x["description"] as? String) ?? (x["desc"] as? String) ?? ""
                    let albumId: String = (x["album_id"] as? NSNumber)?.stringValue ?? ""
                    var it = Item(source: .iqiyi, title: title, cover: poster,
                                  year: String(showDate.prefix(4)),
                                  score: Double(scoreText) ?? 0,
                                  episodeHint: "",
                                  overview: overview,
                                  rankInSource: idx + 1, nativeId: albumId, sourceId: albumId,
                                  detailURL: (x["page_url"] as? String) ?? "")
                    it.category = channel
                    return it
                }
            }
        }
        return []
    }

    // MARK: - 合并

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"

    private static func https(_ s: String) -> String {
        s.hasPrefix("http://") ? "https://" + s.dropFirst("http://".count) : s
    }

    // MARK: - 按关键词查元数据（资源中心搜索页用：用户只输入剧名，海报/简介/演员表自动带出来）

    /// 资源中心搜索页顶部那张「剧卡」的数据，来自四家平台，谁先对上用谁
    struct Lookup: Hashable {
        var source: Source = .bilibili
        var sourceName: String = ""      // 「B 站」「腾讯视频」…
        var title: String = ""
        var cover: String = ""
        var banner: String = ""
        var year: String = ""
        var score: Double = 0
        var kind: String = ""            // 动漫 / 电影 / 剧集
        var episodeHint: String = ""
        var overview: String = ""
        /// 演员 / 配音，一行一个
        var cast: String = ""
        /// 平台侧 id（B 站 = season_id / 优酷 = showId）
        var nativeId: String = ""
        var detailURL: String = ""
    }

    /// 关键词 → 各平台元数据（并发；每一家都是一个「首屏 JSON」接口，不需要 Key）
    ///
    /// - 腾讯：暂无公开的剧集搜索接口（`getPage` 搜剧返回空），先跳过
    /// - 爱奇艺：公开搜索接口只回短视频，先跳过
    /// - B 站：`x/web-interface/search/type`（`media_bangumi` 番剧 + `media_ft` 影视）
    /// - 优酷：`so.youku.com/search/q_<关键词>` 的 SSR 数据
    ///
    /// 结果排序：名字完全一致的在前，其它按评分，这样「选出要追的这部剧」第一张就是正牌。
    static func lookup(keyword: String, limit: Int = 8) async -> [Lookup] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return [] }
        // 没配 TMDB Key 时（用户要的就是「只输名字」）：B 站 / 爱奇艺 / 优酷 三路合并，
        // 任何一家有元数据就能出卡，都有海报 + 简介，B 站还能补声优和总集数。
        // 配了 Key 时 TMDB 已经给了海报，这里只在 TMDB 什么都查不到时兜底，所以这里不再多打接口。
        async let biliCall = bilibiliLookup(keyword: kw, limit: limit)
        async let youkuCall = youkuLookup(keyword: kw, limit: limit)
        async let iqiyiCall = iqiyiLookup(keyword: kw, limit: limit)
        let all = (await biliCall) + (await iqiyiCall) + (await youkuCall)

        /// 名字和关键词的贴合度：2 = 完全一样 / 以关键词开头（「完美世界 第六季」），1 = 中间包含，0 = 只是相似
        func fit(_ t: String) -> Int {
            if t == kw { return 3 }
            if t.hasPrefix(kw) { return 2 }
            if t.contains(kw) { return 1 }
            // 平台之间译名不同（「黑色五叶草」在 B 站 / 爱奇艺叫「黑色四叶草」）：差两个字以内也算相关
            if abs(t.count - kw.count) <= 2, t.count >= 4, kw.count >= 4,
               zip(t, kw).filter({ $0 != $1 }).count <= 2 { return 1 }
            return 0
        }
        // 跨平台同名的只留一条（优先保留有演员表 / 集数的那条）
        var best: [String: Lookup] = [:]
        var order: [String] = []
        for var l in all {
            let key = l.title
            guard let exist = best[key] else { best[key] = l; order.append(key); continue }
            let newWins = (!l.cast.isEmpty && exist.cast.isEmpty)
                || (l.score > exist.score && exist.score == 0)
            if newWins { best[key] = l }
            else if best[key]?.cover.isEmpty == true, !l.cover.isEmpty { l.cover = exist.cover; best[key] = l }
        }
        let merged = order.compactMap { best[$0] }
        return merged.sorted { a, b in
            let fa = fit(a.title), fb = fit(b.title)
            if fa != fb { return fa > fb }
            let sa = a.source == .bilibili ? 1 : 0, sb = b.source == .bilibili ? 1 : 0
            if sa != sb { return sa > sb }          // 同分时 B 站优先（能补声优 / 总集数）
            return a.score > b.score
        }.prefix(limit).map { $0 }
    }

    /// 爱奇艺统一搜索（`mesh.if.iqiyi.com/portal/lw/search/homePageV3`）。
    ///
    /// 只收 `template == 101`（剧集结果），短视频 / 花絮 / 推荐位都不要。
    /// 每部都带：竖版海报 `img`、横版 `imgH`、`year`、`subscriptContent`（「171集全」）、
    /// `brief.value` 简介、`category.value` 类型、`directors` / `actors` 演职员。
    ///
    /// 还顺带解决了「B 站搜不到、客户端搜错」的情况：比如「完美世界」在 B 站搜索接口返回 0 条，
    /// 但爱奇艺能搜到「完美世界合集篇」并给出海报和简介；「黑色五叶草」能搜到「黑色四叶草 171集全」。
    static func iqiyiLookup(keyword: String, limit: Int = 8, session: URLSession = .shared) async -> [Lookup] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty,
              let enc = kw.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "https://mesh.if.iqiyi.com/portal/lw/search/homePageV3"
                            + "?key=\(enc)&pageNum=1&pageSize=20&source=default") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://so.iqiyi.com/", forHTTPHeaderField: "Referer")
        guard let (raw, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let data = root["data"] as? [String: Any],
              let templates = data["templates"] as? [[String: Any]] else { return [] }

        var out: [Lookup] = []
        var seen = Set<String>()
        for t in templates where (t["template"] as? Int) == 101 {
            guard let a = t["albumInfo"] as? [String: Any],
                  let title = (a["title"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !title.isEmpty else { continue }
            let id = (a["qipuId"] as? NSNumber)?.stringValue ?? (a["qipuId"] as? String) ?? ""
            guard seen.insert(id.isEmpty ? title : id).inserted else { continue }
            let channel = (a["channel"] as? String) ?? ""
            let kind: String
            if channel.contains("动漫") { kind = "动漫" }
            else if channel.contains("电影") { kind = "电影" }
            else if channel.contains("电视剧") || channel.contains("剧集") { kind = "剧集" }
            else { kind = "" }
            func str(_ v: Any?) -> String { (v as? String) ?? "" }
            let year = ((a["year"] as? [String: Any])?["value"] as? String) ?? ""
            let brief = ((a["brief"] as? [String: Any])?["value"] as? String) ?? ""
            let intro = str(a["introduction"])
            var people: [String] = []
            for key in ["directors", "actors"] {
                let list = (a[key] as? [String: Any])?["value"] as? [[String: Any]] ?? []
                people += list.compactMap { $0["title"] as? String }
            }
            let cats = ((a["category"] as? [String: Any])?["value"] as? String) ?? ""
            out.append(Lookup(source: .iqiyi, sourceName: "爱奇艺", title: title,
                              cover: str(a["img"]), banner: str(a["imgH"]),
                              year: year, score: 0, kind: kind,
                              episodeHint: str(a["subscriptContent"]),
                              overview: brief.isEmpty ? intro : brief,
                              // 演职员（导演 / 主演），类型标签附在后面一行
                              cast: ([people.joined(separator: "、"), cats]
                                        .filter { !$0.isEmpty }).joined(separator: "\n"),
                              nativeId: id,
                              detailURL: str(a["pageUrl"])))
        }
        return out.prefix(limit).map { $0 }
    }

    /// 单独的 B 站查询（资源中心搜索页「换一个」用，能列出候选剧的横向列表）
    static func bilibiliLookup(keyword: String, limit: Int = 8) async -> [Lookup] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        var hits = await AnimePoster.searchAll(keyword: kw)
        // B 站把「黑色五叶草」标成「黑色四叶草」：名字没对上时，用搜到的第一个名字再搜一次
        if let first = hits.first, first.title != kw, !hits.contains(where: { $0.title == kw }) {
            let retry = await AnimePoster.search(keyword: first.title)
            if let exact = retry.first(where: { $0.title == first.title && $0.seasonId == first.seasonId }) {
                hits = [exact] + hits.filter { $0.seasonId != first.seasonId }
            }
        }
        return hits.prefix(limit).map { a in
            let isAnime = a.category == "国创" || a.category == "番剧"
            return Lookup(source: .bilibili, sourceName: "B 站", title: a.title,
                          cover: a.cover, banner: a.banner, year: a.year, score: a.score,
                          kind: isAnime ? "动漫" : "剧集",
                          episodeHint: a.episodeHint, overview: a.overview,
                          cast: a.voiceActors, nativeId: String(a.seasonId),
                          detailURL: "https://www.bilibili.com/bangumi/play/ss\(a.seasonId)")
        }
    }

    /// 单独的优酷查询（只留对得上的、有封面的，推荐位条目不混进来）
    static func youkuLookup(keyword: String, limit: Int = 8) async -> [Lookup] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let wrapped = "'" + kw + "'"
        var seenTitle = Set<String>()
        let hits = (await YoukuRank.search(keyword: kw)).filter {
            guard !$0.cover.isEmpty else { return false }
            guard $0.title == kw || $0.title.hasPrefix(kw) || $0.title.contains(wrapped) else { return false }
            return seenTitle.insert($0.title).inserted      // 同名重复条目（有的没海报）只留一条
        }
        return hits.prefix(limit).map { y in
            Lookup(source: .youku, sourceName: "优酷", title: y.title,
                   cover: y.cover, banner: y.banner, year: y.badge, score: 0,
                   kind: y.section.isEmpty ? "" : y.section,
                   episodeHint: y.episodeHint, overview: y.desc,
                   cast: "", nativeId: y.id,
                   detailURL: "https://v.youku.com/v_show/id_\(y.id).html")
        }
    }

    /// 剔掉儿童向；同一家内部先把「中配版 / 日语版」这类重复条目去掉（有原版就不留配音版）
    static func clean(_ items: [Item]) -> [Item] {
        var seen = Set<String>()
        var out: [Item] = []
        for it in items {
            if Recommendations.isChildish(it.title) { continue }
            let key = it.normalizedTitle
            guard !key.isEmpty else { continue }
            if seen.insert(key).inserted { out.append(it) }
        }
        return out
    }

    /// 并发拉各平台一个频道的榜单。
    ///
    /// - 动漫：B 站国创榜 + 腾讯动漫频道 + 爱奇艺热播榜 + 优酷动漫频道
    /// - 剧集 / 电影：腾讯电视剧 / 电影频道 + 爱奇艺热播榜（B 站国创榜、优酷动漫页里只有动漫）
    ///
    /// - Parameter limitPerSource: 每家最多取几条（推荐页一次 12 张卡，留两倍给排序/去重）
    /// - Returns: 每家的条目（按平台排行顺序），外加这次没拿到数据的平台
    static func fetchAll(kind: Recommendations.Kind = .anime,
                         limitPerSource: Int = 18,
                         session: URLSession = .shared) async
        -> (sources: [(Source, [Item])], failed: [Source]) {
        let channel = kind.rawValue

        async let tencentCall = tencent(channel: channel, session: session)
        async let iqiyiCall = iqiyi(block: 1, channel: channel, session: session)
        async let youkuCall = YoukuRank.rankList(session: session)
        async let biliCall = AnimePoster.rankList(page: 1, session: session)

        let tencentItems = clean(await tencentCall).filter { $0.category == channel }
        let iqiyiItems = clean(await iqiyiCall).filter { $0.category == channel }

        var sources: [(Source, [Item])] = []
        if kind == .anime {
            let bili = (await biliCall).enumerated().prefix(limitPerSource).map { idx, a in
                Item(source: .bilibili, title: a.title, cover: a.cover, year: a.year,
                     score: a.score, episodeHint: a.episodeHint, overview: a.overview,
                     rankInSource: idx + 1, nativeId: String(a.seasonId),
                     sourceId: String(a.seasonId),
                     detailURL: "https://www.bilibili.com/bangumi/play/ss\(a.seasonId)")
            }
            // 优酷频道首页：只收「正在热播」这类榜单模块（分类横条是推荐位，不进榜）
            let youku = (await youkuCall).filter { $0.inRank }.enumerated().prefix(limitPerSource).map { idx, y in
                Item(source: .youku, title: y.title, cover: y.cover, year: "",
                     score: 0, episodeHint: y.episodeHint, overview: y.desc,
                     rankInSource: idx + 1, nativeId: y.id, sourceId: y.id,
                     category: "动漫",
                     detailURL: "https://v.youku.com/v_show/id_\(y.id).html")
            }
            sources = [(.bilibili, Array(bili)),
                       (.tencent, Array(tencentItems.prefix(limitPerSource))),
                       (.iqiyi, Array(iqiyiItems.prefix(limitPerSource))),
                       (.youku, Array(youku))]
        } else {
            sources = [(.tencent, Array(tencentItems.prefix(limitPerSource))),
                       (.iqiyi, Array(iqiyiItems.prefix(limitPerSource)))]
        }
        return (sources, sources.filter { $0.1.isEmpty }.map(\.0))
    }

    /// 按平台轮转合并（「热度」排序用）：B1 腾讯1 爱奇艺1 优酷1 B2 …
    /// 跨平台同名的只留先出现的（先出现 = 平台顺序靠前的那一家）。
    static func roundRobin(_ sources: [(Source, [Item])], limit: Int) -> [Item] {
        var out: [Item] = []
        var seen = Set<String>()
        let maxLen = sources.map(\.1.count).max() ?? 0
        for i in 0..<maxLen {
            for (_, list) in sources where i < list.count {
                let it = list[i]
                if seen.insert(it.normalizedTitle).inserted {
                    out.append(it)
                    if out.count >= limit { return out }
                }
            }
        }
        return out
    }

    /// 非热度排序：各家内部先按这个字段排好，再轮转合并。
    /// - 评分：分数高的在前（没有评分的排最后）
    /// - 更新时间：`episodeHint` 里的「更新至第 N 话」取 N；「全 N 话 / N话全」算已完结，排后面
    /// - 上映时间：年份新的在前
    static func sortWithinSource(_ items: [Item], by ranking: Recommendations.Ranking) -> [Item] {
        switch ranking {
        case .popular:
            return items
        case .rating:
            return items.sorted { a, b in
                if (a.score > 0) != (b.score > 0) { return a.score > 0 }
                return a.score > b.score
            }
        case .updated:
            return items.sorted { episodeProgress($0.episodeHint) > episodeProgress($1.episodeHint) }
        case .release:
            return items.sorted { a, b in
                let ya = Int(a.year) ?? 0, yb = Int(b.year) ?? 0
                if ya != yb { return ya > yb }
                return a.rankInSource < b.rankInSource
            }
        }
    }

    /// 从「更新至第199话 / 更新至1279话 / 全12话 / 26话全」里取「更新到了第几集」，
    /// 已完结的（全 N 话）算 0，排序时排到在更的后面。
    static func episodeProgress(_ hint: String) -> Int {
        guard !hint.isEmpty else { return 0 }
        if hint.contains("全"), !hint.contains("更新") { return 0 }
        guard let r = hint.range(of: #"\d+"#, options: .regularExpression) else { return 0 }
        return Int(hint[r]) ?? 0
    }

    /// 来源说明文字：「B 站 · 腾讯视频 · 爱奇艺 · 优酷（合并，N 条）」
    static func sourceLine(_ sources: [(Source, [Item])]) -> String {
        let ok = sources.filter { !$0.1.isEmpty }.map(\.0.rawValue)
        return ok.isEmpty ? "四家都没拿到数据" : ok.joined(separator: " · ")
    }
}
