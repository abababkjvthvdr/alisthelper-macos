import Foundation

/// 国内动漫的「海报 + 元数据」。
///
/// 之前国内动漫全靠 TMDB：海报要么是日版图、要么干脆没有（`poster_path` 为空整条就被过滤掉），
/// 简介是英文机翻，演员表是欧美配音，热度更是废的（TMDB 没有国产动画的播放量）。
///
/// 现在以 B 站为准，TMDB 只做后备：
///
/// | 数据 | 来源 | 说明 |
/// | --- | --- | --- |
/// | 海报（竖版 / 横版） | B 站 `cover` / `ss_horizontal_cover` | 官方图，和 B 站国创页一模一样 |
/// | 标题 / 集数进度 / 评分 / 简介 | B 站 | 「更新至第199话」「9.7分」「简介」都能直接看到 |
/// | 年份 / 类型 / 配音演员 / 总集数 | B 站（搜索接口 / 详情接口） | `pubtime`、`styles` 风格、`cv` 声优、`total` 总集数 |
/// | 兜底 | TMDB（有 Key 时） | B 站没有的片（比如只在腾讯/爱奇艺播的）照样走原来的 TMDB 榜 |
///
/// 用到的公开接口（不需要 Cookie、不需要 wbi 签名，只要求带 Referer；都是网页端在用的）：
///
/// * 国创榜（真实播放量排行，46 条）
///   `api.bilibili.com/pgc/web/rank/list?day=3&season_type=4` → `result.list[]`
/// * 番剧搜索（按关键词找国创）**搜索用这个，不是 `pgc/season/index/result`**
///   `api.bilibili.com/x/web-interface/search/type?search_type=media_bangumi&keyword=xx`
///   → `data.result[]`（带 `season_id` / `cover` / `desc` / `media_score` / `pubtime` / `styles` / `cv`）
///   注意：`pgc/season/index/result` 传 keyword 被 B 站无视（永远回默认列表），已弃用。
/// * 番剧详情（总集数 + 简介）
///   `api.bilibili.com/pgc/view/web/season?season_id=xx` → `result.total` / `result.evaluate`
///
/// 全部做成「拿不到就回空数组」，调用方拿空数组就退回原来的 TMDB 逻辑，不会因为 B 站抽风白屏。
enum AnimePoster {

    // MARK: - 模型

    /// 一部国内动漫（海报优先用 B 站官方图）
    struct Anime: Identifiable, Hashable {
        /// `bili-<season_id>`：推荐页列表 id / 去重都用它
        var id: String = ""
        var seasonId: Int = 0
        var title: String = ""
        /// 竖版海报（B 站 `cover`）
        var cover: String = ""
        /// 横版海报（B 站 `ss_horizontal_cover`），详情页头图用
        var banner: String = ""
        /// 「全12话」「更新至第199话」这种，直接当「最近更新」显示
        var episodeHint: String = ""
        var score: Double = 0
        var year: String = ""
        /// 风格，比如「原创/战斗/科幻/热血」
        var styles: String = ""
        /// 简介（B 站 `desc` / 详情 `evaluate`）
        var overview: String = ""
        /// 配音演员「角色：声优」按行，详情页拆成胶囊
        var voiceActors: String = ""
        /// 总集数（详情接口才有，0 = 未知）
        var totalEpisodes: Int = 0
        /// 出处分区：国创 / 番剧
        var category: String = "国创"
        var platform: String = "bilibili"
        /// 对上的 TMDB id（B 站没有的字段靠它兜底；没有就空）
        var tmdbId: String = ""
        var tmdbKind: String = "tv"

        /// 追踪时用的搜索关键词：去掉「中配版 / 日语版」这种后缀，
        /// 资源站上多半只标主干名（搜「明日方舟」比「明日方舟：焰烬曙明 中配版」命中多）。
        var keyword: String {
            var s = title
            for suffix in [" 中配版", " 日语版", " 国语版", " 普通话版"] where s.hasSuffix(suffix) {
                s.removeLast(suffix.count)
            }
            return s.trimmingCharacters(in: .whitespaces)
        }

        /// 声优列表（角色名：声优 → ["角色 声优", ...]）
        var castList: [String] {
            voiceActors.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .map { $0.replacingOccurrences(of: "：", with: " ") }
        }
    }

    // MARK: - 网络

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"

    private static func getJSON(_ url: String,
                                referer: String = "https://www.bilibili.com/",
                                session: URLSession = .shared) async -> [String: Any]? {
        guard let u = URL(string: url) else { return nil }
        var r = URLRequest(url: u)
        r.timeoutInterval = 20
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue(referer, forHTTPHeaderField: "Referer")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await session.data(for: r) else { return nil }
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// 接口通用：`{"code":0,"result"/"data":{...}}`，code 不是 0 就当拿不到
    private static func payload(_ root: [String: Any]?) -> [String: Any]? {
        guard let root, (root["code"] as? Int) == 0 else { return nil }
        return (root["result"] as? [String: Any]) ?? (root["data"] as? [String: Any])
    }

    // MARK: - 榜单

    /// 国创榜（国产动画，真实播放量）。接口只有 46 条，`page` 只用来「换一批」：
    /// 第 1 批 1–12，第 2 批 13–24 …… 超过 46 条绕回第 1 批。
    static func rankList(page: Int, session: URLSession = .shared) async -> [Anime] {
        let root = await getJSON("https://api.bilibili.com/pgc/web/rank/list?day=3&season_type=4",
                                 session: session)
        guard let result = payload(root),
              let list = result["list"] as? [[String: Any]], !list.isEmpty else { return [] }

        let parsed: [(rank: Int, anime: Anime)] = list.enumerated().compactMap { idx, d in
            guard var a = parseEntry(d, fallbackRank: idx + 1) else { return nil }
            a.platform = "bilibili"
            return ((d["rank"] as? Int) ?? (idx + 1), a)
        }
        let ordered = parsed.sorted { $0.rank < $1.rank }.map(\.anime)
        guard !ordered.isEmpty else { return [] }
        let size = 12
        let batches = max(1, Int(ceil(Double(ordered.count) / Double(size))))
        let batch = (max(1, page) - 1) % batches
        return Array(ordered.dropFirst(batch * size).prefix(size))
    }

    /// 按关键词搜国创 / 番剧。**要用 `x/web-interface/search/type`**，
    /// 老接口 `pgc/season/index/result?keyword=` 在 B 站那边被无视了（回的是默认列表）。
    ///
    /// - searchType：`media_bangumi` 番剧（日本 / 国创都有） / `media_ft` 影视（电影、电视剧）。
    ///   电影电视剧也走 B 站：海报、简介、演员表一样是官方数据，省一个 TMDB Key。
    static func search(keyword: String,
                       searchType: String = "media_bangumi",
                       session: URLSession = .shared) async -> [Anime] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty,
              let enc = kw.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return [] }
        let url = "https://api.bilibili.com/x/web-interface/search/type?search_type=\(searchType)&page=1&keyword=\(enc)"
        let root = await getJSON(url, referer: "https://search.bilibili.com/", session: session)
        guard let data = payload(root), let list = data["result"] as? [[String: Any]] else {
            // 搜不到时 B 站回 `data.result: null`（不是空数组）
            return []
        }
        return list.compactMap { d in
            // 搜索结果标题带 `<em class="keyword">` 高亮，parseEntry 里会去掉标签
            parseEntry(d, fallbackRank: 0)
        }
    }

    /// 一个关键词同时搜「番剧」和「影视」（动漫 / 国创都在番剧里，电影电视剧在影视里）。
    ///
    /// 排序：**名字完全一样的排最前**，然后按评分；这样「黑色五叶草」不会先出「研发记录」、
    /// 「月魁传」这类同名衍生。
    static func searchAll(keyword: String, session: URLSession = .shared) async -> [Anime] {
        async let bangumi = search(keyword: keyword, searchType: "media_bangumi", session: session)
        async let films = search(keyword: keyword, searchType: "media_ft", session: session)
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<Int>()
        let all = ((await bangumi) + (await films)).filter { a in
            a.seasonId <= 0 || seen.insert(a.seasonId).inserted
        }
        return all.sorted { a, b in
            let ea = a.title == kw || a.keyword == kw
            let eb = b.title == kw || b.keyword == kw
            if ea != eb { return ea }
            return a.score > b.score
        }
    }

    /// 番剧 / 影视详情：总集数 + 简介 + 演员表
    static func detailFull(seasonId: Int, session: URLSession = .shared)
        async -> (total: Int, evaluate: String, actors: String)? {
        guard seasonId > 0 else { return nil }
        let root = await getJSON("https://api.bilibili.com/pgc/view/web/season?season_id=\(seasonId)",
                                 session: session)
        guard let r = payload(root) else { return nil }
        var total = (r["total"] as? Int) ?? Int((r["total"] as? NSNumber)?.intValue ?? 0)
        if total <= 0, let episodes = r["episodes"] as? [[String: Any]] {
            total = max(episodes.count, (r["total"] as? Int) ?? 0)
        }
        if total <= 0, let epsElse = r["episodes"] as? [[String: Any]] { total = epsElse.count }
        return (total, (r["evaluate"] as? String) ?? "", (r["actors"] as? String) ?? "")
    }

    /// 番剧详情：总集数（`total`）+ 简介（`evaluate`）
    static func detail(seasonId: Int, session: URLSession = .shared) async -> (total: Int, evaluate: String)? {
        guard seasonId > 0 else { return nil }
        let root = await getJSON("https://api.bilibili.com/pgc/view/web/season?season_id=\(seasonId)",
                                 session: session)
        guard let r = payload(root) else { return nil }
        var total = (r["total"] as? Int) ?? Int((r["total"] as? NSNumber)?.intValue ?? 0)
        if total <= 0, let episodes = r["episodes"] as? [[String: Any]] { total = episodes.count }
        return (total, (r["evaluate"] as? String) ?? "")
    }

    /// 国内动漫海报「补全」：B 站先拿海报 / 简介 / 声优，再拿总集数。
    /// 推荐页和详情页都可以直接调，失败就原样返回。
    static func enrich(_ a: Anime) async -> Anime {
        var out = a
        if out.overview.isEmpty || out.voiceActors.isEmpty {
            // 推荐榜里没有简介和声优：用搜索结果补（同一个标题最多打一次接口）
            let hits = await search(keyword: out.title)
            if let hit = hits.first(where: { $0.seasonId == out.seasonId }) ?? hits.first {
                if out.cover.isEmpty { out.cover = hit.cover }
                if out.overview.isEmpty { out.overview = hit.overview }
                if out.voiceActors.isEmpty { out.voiceActors = hit.voiceActors }
                if out.styles.isEmpty { out.styles = hit.styles }
                if out.year.isEmpty { out.year = hit.year }
                if out.score <= 0 { out.score = hit.score }
                if out.seasonId <= 0, hit.seasonId > 0 {
                    out.seasonId = hit.seasonId
                    out.id = hit.id
                    out.category = hit.category
                }
            }
        }
        if out.totalEpisodes <= 0, let d = await detail(seasonId: out.seasonId) {
            out.totalEpisodes = d.total
            if out.overview.isEmpty { out.overview = d.evaluate }
        }
        if out.voiceActors.isEmpty, out.seasonId > 0,
           let r = payload(await getJSON("https://api.bilibili.com/pgc/view/web/season?season_id=\(out.seasonId)")),
           let actors = r["actors"] as? String {
            out.voiceActors = actors
        }
        return out
    }

    /// 进程内缓存（详情页反复点同一张海报时不重复打接口）
    private actor Cache {
        static let shared = Cache()
        private var store: [Int: Anime] = [:]
        func get(_ id: Int) -> Anime? { store[id] }
        func put(_ a: Anime) { store[a.seasonId] = a }
    }

    static func cached(seasonId: Int) async -> Anime? { await Cache.shared.get(seasonId) }
    static func remember(_ a: Anime) async { await Cache.shared.put(a) }

    // MARK: - 解析

    /// 榜单 / 搜索共用：两边字段大同小异，缺的用默认值。
    private static func parseEntry(_ d: [String: Any], fallbackRank: Int) -> Anime? {
        let rawTitle = ((d["title"] as? String) ?? (d["org_title"] as? String) ?? "")
        let title = stripTags(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        let seasonId = int(d["season_id"]) ?? int(d["pgc_season_id"]) ?? int(d["media_id"]) ?? 0
        let newEp = (d["new_ep"] as? [String: Any]) ?? (d["first_ep"] as? [String: Any]) ?? [:]
        let hint = (newEp["index_show"] as? String)
            ?? (d["index_show"] as? String)
            ?? (d["fix_pubtime_str"] as? String)
            ?? ""
        let ratingText = ((d["rating"] as? String) ?? "").replacingOccurrences(of: "分", with: "")
        var score = Double(ratingText) ?? 0
        if score <= 0, let ms = d["media_score"] as? [String: Any] {
            score = (ms["score"] as? NSNumber)?.doubleValue ?? 0
        }
        var cover = (d["cover"] as? String) ?? ""
        if cover.isEmpty { cover = (d["pic"] as? String) ?? "" }
        let banner = (d["ss_horizontal_cover"] as? String) ?? (d["horizontal_cover"] as? String) ?? ""

        var year = year(fromText: hint) ?? ""
        if year.isEmpty, let pt = int(d["pubtime"]), pt > 0 {
            year = String(Calendar.current.component(.year, from: Date(timeIntervalSince1970: TimeInterval(pt))))
        }

        let a = Anime(id: seasonId > 0 ? "bili-\(seasonId)" : "bili-rank-\(fallbackRank)",
                      seasonId: seasonId,
                      title: title,
                      cover: https(cover),
                      banner: https(banner),
                      episodeHint: hint,
                      score: score,
                      year: year,
                      styles: (d["styles"] as? String) ?? "",
                      overview: stripTags((d["desc"] as? String) ?? "")
                          .trimmingCharacters(in: .whitespacesAndNewlines),
                      voiceActors: (d["cv"] as? String) ?? "",
                      totalEpisodes: int(d["total_count"]) ?? 0,
                      category: (d["season_type_name"] as? String) ?? "国创")
        return a
    }

    private static func int(_ any: Any?) -> Int? {
        if let n = any as? Int { return n }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s) }
        return nil
    }

    /// 搜索结果标题带 `<em class="keyword">灵笼</em>` 高亮标签，去掉
    static func stripTags(_ s: String) -> String {
        s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    /// B 站接口里混着 `http://i0.hdslb.com/...`，App Transport Security 会拦，统一升 https
    private static func https(_ s: String) -> String {
        s.hasPrefix("http://") ? "https://" + s.dropFirst("http://".count) : s
    }

    /// 「2011年7月」「2025年10月」这种文字里取年份
    private static func year(fromText text: String) -> String? {
        guard let r = text.range(of: #"(19|20)\d{2}年"#, options: .regularExpression) else { return nil }
        return String(text[r].dropLast())
    }
}
