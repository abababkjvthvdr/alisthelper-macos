import Foundation

/// TMDB 元数据：海报、年份、简介、剧集结构。
///
/// 只做识别用，不下载任何媒体。API key 存在 App 自己的 UserDefaults 里
/// （`rc.tmdb.key`）。没有 key 时全部功能退化为「只用资源标题」，
/// 搜索、转存、追更都不受影响。
struct TmdbItem: Identifiable, Hashable {
    var id: String = ""
    /// 展示用名字：`完美世界 (2021)`
    var name: String = ""
    var originalName: String = ""
    var year: String = ""
    /// 海报地址
    var poster: String = ""
    /// 简介
    var overview: String = ""
    /// tv / movie
    var kind: String = "tv"
    /// 评分
    var rating: Double = 0
    /// 最近更新日期（剧集=最后一集播出，电影=数字发行；都没有就退回首播/上映）
    var updated: String = ""

    var typeLabel: String { kind == "movie" ? "电影" : "剧集" }

    /// 进搜索页候选列表时统一成 `TMDBID-tv` / `TMDBID-movie`：
    /// 推荐页的条目 id 是 `xxx-剧集` 这种，搜索页要拿它反查 TMDB 数字 id，
    /// 不统一就会出现「点一下换这部，海报 / 集数全空」。
    func asSearchItem(overview: String) -> TmdbItem {
        var t = self
        var kindStr = kind
        if kindStr != "movie" && kindStr != "tv" { kindStr = kind == "电影" ? "movie" : "tv" }
        let head = id.split(separator: "-").first.map(String.init) ?? id
        if let n = Int(head), n > 0 { t.id = "\(n)-\(kindStr)" } else { t.id = id }
        t.kind = kindStr
        if !overview.isEmpty { t.overview = overview }
        return t
    }

    /// 转存用的剧名目录名：`完美世界 (2021)`
    var folderName: String { year.isEmpty ? name : "\(name) (\(year))" }
}

final class TmdbClient {
    static let shared = TmdbClient()

    private let defaults = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        // 20 秒对 TMDB 来说太长了：国内 api.themoviedb.org 会一直吊着，
        // 换成 8 秒，失败就立刻换域名。
        cfg.timeoutIntervalForRequest = 8
        cfg.waitsForConnectivity = false
        // 走系统代理设置（Clash / Surge 之类的 HTTP 代理）。macOS 的 URLSession
        // 只有在显式设置时才会带上代理；不设的话，开了代理也照样直连 → 超时。
        cfg.connectionProxyDictionary = SystemProxy.sessionDictionary()
        return URLSession(configuration: cfg)
    }()

    /// 语言：默认简体中文，可以在设置里改。
    var language: String {
        get { defaults.string(forKey: "rc.tmdb.lang") ?? "zh-CN" }
        set { defaults.set(newValue, forKey: "rc.tmdb.lang") }
    }

    static var hasKey: Bool { !currentKey.isEmpty }

    static var currentKey: String {
        // 用户可能从网页复制时带上了看不见的字符、换行、或者把整个
        // `api_key=xxxx` 一起粘进来，这里统一清洗一次，避免「看着填了却无效」。
        let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        return normalizeKey(d.string(forKey: "rc.tmdb.key") ?? "")
    }

    /// 清洗用户粘贴的 key：
    /// - 去掉空白、换行、零宽字符、中英文引号
    /// - 如果粘的是 `api_key=xxx` 或整条 URL，只取 key 本身
    static func normalizeKey(_ raw: String) -> String {
        var k = raw
        k = k.replacingOccurrences(of: "\u{200B}", with: "")
        k = k.replacingOccurrences(of: "\u{FEFF}", with: "")
        k = k.replacingOccurrences(of: "\u{00A0}", with: "")
        k = k.replacingOccurrences(of: "\"", with: "")
        k = k.replacingOccurrences(of: "\u{201C}", with: "")
        k = k.replacingOccurrences(of: "\u{201D}", with: "")
        k = k.replacingOccurrences(of: "'", with: "")
        k = k.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = k.range(of: "api_key=") {
            k = String(k[r.upperBound...])
        }
        // URL 形式时截掉后面的 & 参数
        if let amp = k.firstIndex(of: "&") { k = String(k[..<amp]) }
        if let q = k.firstIndex(of: "?") { k = String(k[(k.index(after: q))...]) }
        return k.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var apiKey: String { Self.currentKey }

    // MARK: - 走哪个 TMDB 通道
    //
    // 1. 自己填了 Key（设置里）→ 直连 api.tmdb.org / api.themoviedb.org，永远优先；
    // 2. 没填 Key、且设置里打开了「公共 TMDB 通道」→ 走第三方地址
    //    `rc.tmdb.proxy`（默认是 mediary-scout 作者公开的那个 Worker）。
    //    这条通道是别人的 Key 和服务器，所以默认关闭，由用户在设置里自己打开 / 换地址。

    static let defaultProxyURL = "https://tmdb-proxy.mediaryscout.app"

    private static var defaultsRef: UserDefaults {
        UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
    }

    /// 用户是否允许用别人的公共 TMDB 通道
    static var usesPublicProxy: Bool { defaultsRef.bool(forKey: "rc.tmdb.proxy.enabled") }
    /// 公共通道地址（可改，以后可以换成自己部署的 CF Worker）
    static var proxyURLString: String {
        let raw = (defaultsRef.string(forKey: "rc.tmdb.proxy") ?? "").trimmingCharacters(in: .whitespaces)
        return raw.isEmpty ? defaultProxyURL : raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// 当前能不能拿到 TMDB 数据（自己的 Key，或者打开了公共通道）
    static var hasAccess: Bool { hasKey || usesPublicProxy }

    // MARK: - 自检（用户报「以前有海报，现在没有」时，界面直接写清楚原因）

    /// 最近一次 TMDB 请求的结果（成功/失败原因），所有搜索页共用一份。
    /// 以前出错只写进日志文件，界面上只有一句「没在 TMDB 里匹配到」——
    /// 分不清是「Key 失效」「网络连不上」还是「真没这部剧」。
    final class Health: @unchecked Sendable {
        var ok = false
        var statusCode = 0
        var message = ""
        var host = ""
        var checkedAt = Date.distantPast
    }
    private static let diagnostics = Health()

    /// 最近一次 TMDB 自检
    static var lastHealth: Health { diagnostics }

    static func noteHealth(ok: Bool, status: Int, message: String, host: String) {
        diagnostics.ok = ok
        diagnostics.statusCode = status
        diagnostics.message = message
        diagnostics.host = host
        diagnostics.checkedAt = Date()
    }

    /// 界面上显示的短句：`TMDB 正常（api.tmdb.org）` / `TMDB 连不上：…（api.tmdb.org）`
    static var healthText: String {
        let h = lastHealth
        if h.checkedAt == .distantPast { return "" }
        if h.ok { return "TMDB 正常（\(h.host)）" }
        if h.statusCode == 401 || h.statusCode == 403 {
            return "TMDB Key 失效或无权限（\(h.statusCode)）—— 去「设置 → TMDB」重新填一次 Key"
        }
        if h.statusCode > 0 { return "TMDB 返回 \(h.statusCode)（\(h.host)）" }
        return "TMDB 连不上：\(h.message.isEmpty ? "网络不通" : h.message)（\(h.host)）"
    }

    /// 现在应该用的通道模式
    var mode: Mode { Self.hasKey ? .ownKey : (Self.usesPublicProxy ? .publicProxy : .none) }

    enum Mode { case ownKey, publicProxy, none }

    /// 候选接口域名，按顺序试。
    ///
    /// 国内网络下 `api.themoviedb.org` 会被 DNS 污染/连接超时，
    /// 而 `api.tmdb.org` 走的是同一套接口、同一个 key，国内可以直连。
    private static let hosts = ["https://api.tmdb.org", "https://api.themoviedb.org"]
    /// 上一次成功用过的域名。国内网络下 api.themoviedb.org 会超时，
    /// 记住这个成功的，下次直接用它，少等一次 20 秒超时。
    nonisolated(unsafe) private static var preferredHost: String?
    static func rememberHost(_ h: String) { preferredHost = h }
    /// 只返回**域名**（不带 `/3`）：
    /// 自有 Key → api.tmdb.org / api.themoviedb.org；公共通道 → tmdb-proxy 地址。
    /// `/3` 前缀和 query 统一在 `send()` 里拼一次，避免「base 带 /3 + 再拼 /3」变成 `/3/3/…` 404。
    private var base: String {
        if Self.hasKey { return Self.preferredHost ?? Self.hosts[0] }
        return Self.proxyURLString
    }

    /// 某个域名下这条路径的完整地址（自有 Key 加 `/3`，公共通道不加）
    private func urlString(host: String, path: String, query: [URLQueryItem]) -> String? {
        // 路径统一去掉开头的 /3，再由这里加一次：以前 hosts 自带 /3、这里又加 /3，
        // 结果所有请求都变成 /3/3/… 一路 404（推荐页空、搜索页空、改名也拿不到 TMDB 名字）。
        var p = path
        while p.hasPrefix("/3/") { p = String(p.dropFirst(2)) }
        if !p.hasPrefix("/") { p = "/" + p }
        let root = Self.hasKey ? host + "/3" : host
        guard var comps = URLComponents(string: root + p) else { return nil }
        comps.queryItems = query
        return comps.url?.absoluteString
    }

    // MARK: - 搜索

    /// 搜一部剧/电影。中英文都试一次，按相关度+热度挑最像的那条。
    func search(_ keyword: String, kind: String? = nil) async -> [TmdbItem] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty, Self.hasAccess else { return [] }
        var out: [TmdbItem] = []
        for k in (kind == nil ? ["tv", "movie"] : [kind!]) {
            // 两遍：默认语言、中文（zh-CN）。
            // 国产剧 / 动漫在 TMDB 上常是「英文条目 + 中文译名 + 中文海报」：
            // 只按英文名搜「完美世界」也能搜到，但 `name` 是 `Perfect World`，
            // 名字对不上就会被筛掉，界面上就显示「没在 TMDB 里匹配到」。
            let payload = await get("/search/\(k)", ["query": kw, "include_adult": "false"])
            out += parse(payload, kind: k)
            let zh = await get("/search/\(k)", ["query": kw, "include_adult": "false", "language": "zh-CN"])
            out += parse(zh, kind: k)
        }
        // 同一条目会出现两次（英文名 / 中文名）：合并成一条，名字用「干净」的那个
        var byID: [String: TmdbItem] = [:]
        var order: [String] = []
        for var it in out {
            if var exist = byID[it.id] {
                // 中文名那个条目名更短更干净（`完美世界` 而不是 `完美世界 (电视剧)`）
                if cleaner(exist.name, it.name) { exist.name = it.name }
                if exist.originalName.isEmpty { exist.originalName = it.originalName }
                if exist.overview.count > it.overview.count { it.overview = exist.overview }
                if exist.poster.isEmpty { it.poster = exist.poster }
                byID[it.id] = exist
            } else {
                byID[it.id] = it
                order.append(it.id)
            }
        }
        let merged = order.compactMap { byID[$0] }
        // 相关度：名字和关键词一致优先（中文原题 / 中文译名 / 原名都算），其次年份新的
        let lower = kw.lowercased()
        func exact(_ t: TmdbItem) -> Bool {
            t.name.lowercased() == lower || t.originalName.lowercased() == lower
        }
        return merged.sorted { a, b in
            let ea = exact(a), eb = exact(b)
            if ea != eb { return ea }
            // 同名同年既有剧集又有电影（如《东京复仇者》tv/105009 与 movie/698201）：
            // 剧集排前面，避免默认选中同名电影、把连载剧存进「电影」。
            if a.year == b.year, a.kind != b.kind { return a.kind == "tv" }
            return a.year > b.year
        }
    }

    /// `a` 比 `b` 干净吗？带头衔括号（`(电视剧)`、`(2021)`）的算不干净。
    private func cleaner(_ a: String, _ b: String) -> Bool {
        func dirty(_ s: String) -> Bool { s.contains("(") || s.contains("（") }
        return dirty(a) && !dirty(b)
    }

    /// 一部剧 / 电影最合适的那张海报。
    ///
    /// 以前直接用 `poster_path`（默认语言那张）：国产剧在 TMDB 上默认语言是英文，
    /// 拿到的常常是欧美版 / 横版图，甚至干脆没有。这里查 `/images`，
    /// 优先中文海报，再按投票数、尺寸挑；一张都没有才退回 `poster_path`。
    func bestPoster(id: String, kind: String, fallback: String) async -> String {
        guard Self.hasAccess, !id.isEmpty else { return fallback }
        let payload = await get("/\(kind)/\(id)/images", ["include_image_language": "zh,en,null"])
        guard let dict = payload as? [String: Any],
              let posters = dict["posters"] as? [[String: Any]], !posters.isEmpty else { return fallback }
        func score(_ p: [String: Any], chinese: Bool) -> Double {
            let votes = (p["vote_average"] as? NSNumber)?.doubleValue ?? 0
            let votesCount = (p["vote_count"] as? NSNumber)?.doubleValue ?? 0
            let w = (p["width"] as? NSNumber)?.doubleValue ?? 0
            let h = (p["height"] as? NSNumber)?.doubleValue ?? 0
            // 竖版才算海报（横版图当海报显示会被裁成一截）
            let portrait = h > 0 && w > 0 && h >= w * 1.2 ? 1.0 : 0.0
            return (chinese ? 1000 : 0) + portrait * 100 + votes * 10 + min(votesCount, 20) + w / 1000
        }
        let zh = posters.filter { ($0["iso_639_1"] as? String) == "zh" }
        let pool = zh.isEmpty ? posters : zh
        guard let best = pool.max(by: { score($0, chinese: zh.isEmpty ? false : true) < score($1, chinese: zh.isEmpty ? false : true) }),
              let path = best["file_path"] as? String, !path.isEmpty else { return fallback }
        return "https://image.tmdb.org/t/p/w500\(path)"
    }

    /// 猜一个关键词最可能是哪部（搜索结果的第一个即最佳）。
    func best(_ keyword: String, kind: String? = nil) async -> TmdbItem? {
        await search(keyword, kind: kind).first
    }

    /// 按「剧名 + 年份」选唯一的那一条，选不准就返回 nil。
    ///
    /// 用户的规则：**电影和剧集/动漫都要带年份**，同一个片名可能有好几部。
    ///
    /// 真实例子（搜「仙逆」在 TMDB 的结果）：
    ///   tv     223911  仙逆 (2023)              ← 正剧，200 集
    ///   movie 1599191  仙逆剧场版：弑仙之战 (2026)  ← 完全不同的另一部
    ///   tv     292307  仙逆合集篇 (2025)
    /// 以前 `best()` 直接取第一条，碰上排序靠前的剧场版，整部剧的集数上限就会按电影算。
    ///
    /// - `year` 为空：只接受「唯一」入口（有多个不同年份/类型的同名条目就返回 nil，宁可不动）
    /// - `year` 有值：只认年份一致（允许差 1 年，跨年播出很常见）且类型一致的
    func best(keyword: String, kind: String?, year: String) async -> TmdbItem? {
        let items = await search(keyword, kind: kind)
        guard !items.isEmpty else { return nil }
        let want = year.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !want.isEmpty, let wy = Int(want.prefix(4)) else {
            // 没给年份：只有「唯一」那一条才敢用（同名的多部一律不猜）
            return items.count == 1 ? items[0] : nil
        }
        let sameYear = items.filter {
            guard let iy = Int($0.year.prefix(4)) else { return false }
            return abs(iy - wy) <= 1
        }
        if let hit = sameYear.first { return hit }
        return nil       // 年份对不上：宁可不匹配，也不拿错片
    }

    /// 按 id 取详情（带集数/季数信息）。
    /// 集数是「这部剧总共多少集」，用来判断分享里的集号合不合理：
    /// 完美世界一共 280 集，那标题里写 289 集的就不可能是这一部。
    func detail(id: String, kind: String) async -> (item: TmdbItem, seasons: Int, episodes: Int, raw: [String: Any]?)? {
        guard Self.hasAccess, !id.isEmpty else { return nil }
        // 先要中文详情：名字 / 简介 / 海报都以中文那条为准，
        // 拿不到再用默认语言的（海外剧这样做和以前一样）。
        var dict = await get("/\(kind)/\(id)", ["language": "zh-CN"]) as? [String: Any]
        if dict == nil { dict = await get("/\(kind)/\(id)", [:]) as? [String: Any] }
        // 带 `/images` 再要一次：中文条目常常没海报，这里把它一起取回来（省一次请求）
        if dict == nil {
            var p = ["append_to_response": "images", "include_image_language": "zh,en,null"]
            p["language"] = "zh-CN"
            dict = await get("/\(kind)/\(id)", p) as? [String: Any]
        }
        guard let dict else { return nil }
        var item = parseOne(dict, kind: kind)
        // 中文条目可能没写海报：去 /images 里挑最合适的一张（中文优先）
        item.poster = await bestPoster(id: id, kind: kind, fallback: item.poster)
        let seasons = (dict["number_of_seasons"] as? NSNumber)?.intValue ?? 0
        let episodes = (dict["number_of_episodes"] as? NSNumber)?.intValue ?? 0
        return (item, seasons, episodes, dict)
    }

    /// 演职人员（详情页用）：前 8 位演员 + 导演。
    func credits(id: String, kind: String) async -> [String] {
        guard Self.hasAccess, !id.isEmpty else { return [] }
        let payload = await get("/\(kind)/\(id)/credits", [:])
        guard let dict = payload as? [String: Any] else { return [] }
        var out: [String] = []
        let cast = dict["cast"] as? [[String: Any]] ?? []
        for c in cast.prefix(8) {
            if let n = c["name"] as? String, !n.isEmpty { out.append(n) }
        }
        let crew = dict["crew"] as? [[String: Any]] ?? []
        let directors = crew.filter { ($0["job"] as? String) == "Director" }
            .compactMap { $0["name"] as? String }
        if !directors.isEmpty { out.append("导演 " + directors.prefix(2).joined(separator: " / ")) }
        return out
    }

    /// 带完整参数的 discover（推荐页的分类 / 排序 / 平台过滤都走这里）。
    func discoverRaw(kind: String, params: [String: String], page: Int) async -> [TmdbItem] {
        guard Self.hasAccess else { return [] }
        var p = params
        p["page"] = String(max(1, page))
        p["include_adult"] = "false"
        let payload = await get("/discover/\(kind)", p)
        return parse(payload, kind: kind)
    }

    /// 只要集数（带一天缓存）。搜索页挑版本、追更巡检都用它。
    func episodeCount(id: String, kind: String) async -> Int {
        let f = cacheDir.appendingPathComponent("eps_" + id + "_" + kind + ".txt")
        if let data = FileManager.default.contents(atPath: f.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
           let m = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(m) < 86400,
           let text = String(data: data, encoding: .utf8), let n = Int(text) {
            return n
        }
        guard let d = await detail(id: id, kind: kind), d.episodes > 0 else { return 0 }
        try? String(d.episodes).data(using: .utf8)?.write(to: f)
        return d.episodes
    }

    /// 某一季一共多少集（`/tv/{id}/season/{n}` 的 episodes 条数）；查不到返回 0。
    func seasonEpisodeCount(id: String, season: Int) async -> Int {
        guard Self.hasAccess, !id.isEmpty, season > 0 else { return 0 }
        let f = cacheDir.appendingPathComponent("eps_\(id)_s\(season).txt")
        if let data = FileManager.default.contents(atPath: f.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
           let m = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(m) < 86400,
           let text = String(data: data, encoding: .utf8), let n = Int(text) {
            return n
        }
        let payload = await get("/tv/\(id)/season/\(season)", [:])
        guard let dict = payload as? [String: Any] else { return 0 }
        let n = (dict["episodes"] as? [[String: Any]])?.count ?? 0
        if n > 0 { try? String(n).data(using: .utf8)?.write(to: f) }
        return n
    }

    /// TMDB 记录的正式季数（`/tv/{id}` 的 seasons 里最大 season_number，排除 Season 0 特别篇）。
    /// 用来核对资源站/文件名里的 S06 这类发布组拆卷编号是否超出官方季数，带一天缓存。
    func maxSeasonNumber(id: String, kind: String) async -> Int {
        guard Self.hasAccess, !id.isEmpty, kind == "tv" else { return 0 }
        let f = cacheDir.appendingPathComponent("seasons_\(id).txt")
        if let data = FileManager.default.contents(atPath: f.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
           let m = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(m) < 86400,
           let text = String(data: data, encoding: .utf8), let n = Int(text) {
            return n
        }
        var dict = await get("/\(kind)/\(id)", ["language": "zh-CN"]) as? [String: Any]
        if dict == nil { dict = await get("/\(kind)/\(id)", [:]) as? [String: Any] }
        let seasons = dict?["seasons"] as? [[String: Any]] ?? []
        let n = seasons.compactMap { d -> Int? in
            let sn = (d["season_number"] as? NSNumber)?.intValue ?? 0
            let cnt = (d["episode_count"] as? NSNumber)?.intValue ?? 0
            return (sn >= 1 && cnt > 0) ? sn : nil
        }.max() ?? 0
        if n > 0 { try? String(n).data(using: .utf8)?.write(to: f) }
        return n
    }

    /// 每一季各多少集（`/tv/{id}` 里的 seasons 列表：`[{"season_number":1,"episode_count":12}, …]`）。
    /// 季数 <= 1 的剧返回空数组 —— 单季的剧不需要选季。
    func seasonEpisodeList(id: String, kind: String) async -> [Int] {
        guard Self.hasAccess, !id.isEmpty, kind == "tv" else { return [] }
        var dict = await get("/\(kind)/\(id)", ["language": "zh-CN"]) as? [String: Any]
        if dict == nil { dict = await get("/\(kind)/\(id)", [:]) as? [String: Any] }
        guard let dict else { return [] }
        let seasons = dict["seasons"] as? [[String: Any]] ?? []
        let real = seasons.compactMap { d -> (Int, Int)? in
            let n = (d["season_number"] as? NSNumber)?.intValue ?? 0
            let c = (d["episode_count"] as? NSNumber)?.intValue ?? 0
            return (n >= 1 && c > 0) ? (n, c) : nil
        }.sorted { $0.0 < $1.0 }
        guard real.count > 1 else { return [] }
        // 季号可能不连续（第 2 季没有）：按最大季号铺，缺的写 0
        let maxSeason = real.map(\.0).max() ?? 0
        var out = Array(repeating: 0, count: maxSeason)
        for (n, c) in real where n <= maxSeason { out[n - 1] = c }
        return out
    }

    /// 现在总共播到第几集、下一集哪天播（`next_episode_to_air`）。电影返回 0。
    /// 返回值：`aired` = 已经播到的总集数（第 2 季第 3 集 = 前面各季 + 3），`nextDate` = 下一集日期
    func airStatus(id: String, seasonTotals: [Int] = []) async -> (aired: Int, nextDate: String) {
        guard Self.hasAccess, !id.isEmpty else { return (0, "") }
        let f = cacheDir.appendingPathComponent("air_\(id).txt")
        // 0 是「上一版没能算出来」的历史缓存：不算数，重新查一次
        if let data = FileManager.default.contents(atPath: f.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
           let m = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(m) < 3600,
           let text = String(data: data, encoding: .utf8),
           (Int(text.split(separator: "|", omittingEmptySubsequences: false).first ?? "") ?? 0) > 0 {
            let parts = text.split(separator: "|", omittingEmptySubsequences: false)
            return (Int(parts.first ?? "") ?? 0, parts.count > 1 ? String(parts[1]) : "")
        }
        // 用和上面缓存同一个接口（detail 里的那份），保证「已播 / 总集数」来自同一条记录
        guard let d = await detail(id: id, kind: "tv") else { return (0, "") }
        let raw = d.raw ?? [:]
        var aired = 0
        if let n = raw["last_episode_to_air"] as? [String: Any] {
            let sn = (n["season_number"] as? NSNumber)?.intValue ?? 1
            let ep = (n["episode_number"] as? NSNumber)?.intValue ?? 0
            let before = seasonTotals.prefix(max(0, sn - 1)).reduce(0, +)
            aired = before + ep
        } else {
            aired = d.episodes   // 已完结的剧：总集数就是已播集数
        }
        var next = ""
        if let n = raw["next_episode_to_air"] as? [String: Any], let date = n["air_date"] as? String, !date.isEmpty {
            next = date
        }
        try? "\(aired)|\(next)".data(using: .utf8)?.write(to: f)
        return (aired, next)
    }

    // MARK: - 发现（首页推荐）

    /// 发现（用于首页推荐）。`page` 支持翻页：每次点刷新换一页就是新的推荐。
    func discover(kind: String, region: String = "CN", page: Int = 1) async -> [TmdbItem] {
        guard Self.hasAccess else { return [] }
        let payload = await get("/discover/\(kind)", [
            "with_origin_country": region,
            "sort_by": "popularity.desc",
            "page": String(max(1, page)),
            "include_adult": "false",
        ])
        return parse(payload, kind: kind)
    }

    /// 热门剧集（本周）。
    func trending(kind: String = "tv", window: String = "week") async -> [TmdbItem] {
        guard Self.hasAccess else { return [] }
        let payload = await get("/trending/\(kind)/\(window)", [:])
        return parse(payload, kind: kind)
    }

    /// 校验 key 是否可用。
    func verify() async -> Bool {
        guard !apiKey.isEmpty else { return false }
        let payload = await get("/configuration", [:])
        return payload != nil
    }

    // MARK: - 底层

    private func get(_ path: String, _ params: [String: String]) async -> Any? {
        let usingProxy = !Self.hasKey
        var items: [URLQueryItem] = []
        if !usingProxy { items.append(URLQueryItem(name: "api_key", value: apiKey)) }
        // 只在调用方没传 language 时补默认值。search() 中文那遍会自己传
        // language=zh-CN，若这里再补一次就成了「两个 language 参数」，
        // TMDB 直接回 400 Invalid parameters（实测单 language=200、双 language=400），
        // 表现就是搜一部剧时日志疯狂刷 400、候选列表却空着。
        if !params.keys.contains("language") {
            items.append(URLQueryItem(name: "language", value: language))
        }
        for (k, v) in params { items.append(URLQueryItem(name: k, value: v)) }
        guard let full = urlString(host: base, path: path, query: items),
              let url = URL(string: full) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // 支持两种写法：
        //   1) v3 API Key（32 位十六进制）→ 走 ?api_key=
        //   2) v4 读取访问令牌（以 eyJ 开头的 JWT）→ 走 Authorization: Bearer
        // 用户从 TMDB 设置页复制哪个都行，这里自动判断。
        if !usingProxy && apiKey.hasPrefix("eyJ") {
            let noKey = items.filter { $0.name != "api_key" }
            guard let final = urlString(host: base, path: path, query: noKey),
                  let finalURL = URL(string: final) else { return nil }
            var bearer = URLRequest(url: finalURL)
            bearer.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            bearer.setValue("application/json", forHTTPHeaderField: "Accept")
            req = bearer
        }
        return await send(req)
    }

    /// 发请求，遇到网络失败自动换下一个域名重试。
    /// 401/404 这类是 key 或路径问题，不用换域名。
    private func send(_ req: URLRequest) async -> Any? {
        // 自有 Key：先试上次成功的域名，再试另一个；公共通道只有一个地址。
        let hosts = Self.hasKey ? [base] + Self.hosts.filter { $0 != base } : [base]
        // 请求里带着的路径 / query：拆出来，换域名时按新域名重新拼一次（/3 只加一次）
        guard let comps = req.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else {
            return nil
        }
        let rawPath = comps.path
        // req.url 里可能已经带了 `/3`（get() 拼的是带 /3 的完整地址），这里统一剥掉，
        // 让 urlString() 按当前域名重新加一次——否则就是 /3/3/… 的 404
        var path = rawPath
        while path.hasPrefix("/3/") { path = String(path.dropFirst(2)) }
        let query = comps.queryItems ?? []
        for host in hosts where !host.isEmpty {
            guard let full = urlString(host: host, path: path, query: query),
                  let url = URL(string: full) else { continue }
            var tryReq = req
            tryReq.url = url
            guard let (data, resp) = try? await session.data(for: tryReq) else { continue }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                Self.rememberHost(host)
                Self.noteHealth(ok: true, status: 200, message: "", host: host)
                return try? JSONSerialization.jsonObject(with: data)
            }
            // 把 TMDB 自己回的话记下来（`msg` / `errors`），界面上能直接看到原因，
            // 不用再靠猜「到底是 Key 失效还是网络不通」。
            var detail = ""
            if let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if let m = dict["status_message"] as? String { detail = m }
                if let errs = dict["errors"] as? [Any], !errs.isEmpty { detail = "\(errs)" }
            }
            DistLog.write("tmdb http-\(code) \(host) line=\(rawPath) \(detail)")
            Self.noteHealth(ok: false, status: code, message: detail, host: host)
            if code == 401 || code == 404 {
                // key 无效 / 路径不存在：换域名也没用
                return nil
            }
        }
        if Self.lastHealth.statusCode == 0 {
            Self.noteHealth(ok: false, status: 0, message: "网络连不上", host: hosts.first ?? "")
        }
        return nil
    }

    private func parse(_ payload: Any?, kind: String) -> [TmdbItem] {
        guard let dict = payload as? [String: Any],
              let list = dict["results"] as? [[String: Any]] else { return [] }
        return list.map { parseOne($0, kind: kind) }.filter { !$0.name.isEmpty && !$0.id.isEmpty }
    }

    private func parseOne(_ d: [String: Any], kind: String) -> TmdbItem {
        let name = (d["name"] as? String) ?? (d["title"] as? String) ?? ""
        let original = (d["original_name"] as? String) ?? (d["original_title"] as? String) ?? ""
        let date = (d["first_air_date"] as? String) ?? (d["release_date"] as? String) ?? ""
        // 「最近更新」用：剧集看最后一集播出日，电影看数字版发行日，都没有再退回首播/上映
        let lastAir = (d["last_air_date"] as? String) ?? ""
        let digital = (d["digital_release_date"] as? String) ?? "" 
        let posterPath = (d["poster_path"] as? String) ?? ""
        return TmdbItem(
            id: String((d["id"] as? NSNumber)?.intValue ?? 0),
            name: name,
            originalName: original,
            year: date.isEmpty ? "" : String(date.prefix(4)),
            poster: posterPath.isEmpty ? "" : "https://image.tmdb.org/t/p/w342\(posterPath)",
            overview: (d["overview"] as? String) ?? "",
            kind: kind,
            rating: (d["vote_average"] as? NSNumber)?.doubleValue ?? 0,
            updated: firstNonEmpty(lastAir, digital, date)
        )
    }

    private func firstNonEmpty(_ xs: String...) -> String {
        xs.first { !$0.isEmpty } ?? ""
    }

    /// 用最"便宜"的方式确认 key：/configuration 返回 200 就算通。
    /// 这里额外返回状态码，方便区分「key 不对」和「网络不通」。
    /// 自检：真正的请求地址 + 状态码（用户报「填了 Key 一直 404」时用来一眼看出来）
    func debugProbe() async -> [String] {
        var out: [String] = []
        out.append("hasAccess=\(Self.hasAccess) hasKey=\(Self.hasKey) proxy=\(Self.usesPublicProxy) base=\(base)")
        for host in (Self.hasKey ? Self.hosts : [base]) {
            let items = [URLQueryItem(name: "api_key", value: apiKey), URLQueryItem(name: "language", value: language)]
            let full = urlString(host: host, path: "/configuration", query: items) ?? "nil"
            var req = URLRequest(url: URL(string: full) ?? URL(string: "https://x.invalid")!)
            req.timeoutInterval = 10
            let code = (try? await session.data(for: req)).map { (($0.1 as? HTTPURLResponse)?.statusCode ?? -4) } ?? -5
            out.append("\(code) \(full.replacingOccurrences(of: apiKey, with: "KEY"))")
        }
        return out
    }

    func verifyStatus() async -> Int {
        let usingProxy = !Self.hasKey
        guard !apiKey.isEmpty || usingProxy else { return -1 }
        var items: [URLQueryItem] = [URLQueryItem(name: "language", value: language)]
        if !usingProxy && !apiKey.hasPrefix("eyJ") {
            items.append(URLQueryItem(name: "api_key", value: apiKey))
        }
        // 自有 Key 两个官方域名都试；公共通道只试它自己
        let hosts = usingProxy ? [base] : Self.hosts
        for host in hosts {
            guard let full = urlString(host: host, path: "/configuration", query: items),
                  let url = URL(string: full) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 10
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if !usingProxy && apiKey.hasPrefix("eyJ") {
                req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            guard let (_, resp) = try? await session.data(for: req) else { continue }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -4
            if code == 200 || code == 401 { return code }
        }
        return -3
    }

    // MARK: - 本地缓存（同一个关键词一天内不重复打接口）

    private var cacheDir: URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("rc_tmdb_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func cachedBest(_ keyword: String) -> TmdbItem? {
        let f = cacheDir.appendingPathComponent(safe(keyword) + ".json")
        guard let data = FileManager.default.contents(atPath: f.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
              let m = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(m) < 86400,
              let item = try? JSONDecoder().decode(TmdbItem.self, from: data) else { return nil }
        return item
    }

    func storeCache(_ keyword: String, _ item: TmdbItem) {
        let f = cacheDir.appendingPathComponent(safe(keyword) + ".json")
        if let data = try? JSONEncoder().encode(item) { try? data.write(to: f) }
    }

    private func safe(_ s: String) -> String {
        s.replacingOccurrences(of: "/", with: "_")
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "x"
    }
}

extension TmdbItem: Codable {}


/// 从「系统设置 → 网络 → 代理」里读当前的 HTTP / HTTPS / SOCKS 代理。
/// 读不到就返回空字典（直连）。这样用户在系统里开了代理，App 内也自动走代理。
enum SystemProxy {
    static func sessionDictionary() -> [AnyHashable: Any] {
        var out: [AnyHashable: Any] = [:]
        let cf = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
        func enabled(_ key: String) -> Bool { (cf[key] as? NSNumber)?.boolValue ?? (cf[key] as? Bool) ?? false }
        func str(_ key: String) -> String? {
            if let v = cf[key] as? String, !v.isEmpty { return v }
            return nil
        }
        func num(_ key: String) -> Int? { (cf[key] as? NSNumber)?.intValue }
        // 1) HTTP 代理
        var host = str("HTTPProxy")
        var port = num("HTTPPort")
        var kind: String = "http"
        // 2) 只有 HTTPS 代理时也用它（CONNECT 隧道）
        if host == nil, enabled("HTTPSEnable") { host = str("HTTPSProxy"); port = num("HTTPSPort") }
        // 3) SOCKS
        if host == nil, enabled("SOCKSEnable") {
            host = str("SOCKSProxy"); port = num("SOCKSPort"); kind = "socks"
        }
        guard let h = host, let p = port, enabled("HTTPEnable") || enabled("HTTPSEnable") || enabled("SOCKSEnable") else {
            return out
        }
        if kind == "socks" {
            out["SOCKSEnable"] = 1
            out["SOCKSProxy"] = h
            out["SOCKSPort"] = p
        } else {
            out["HTTPProxy"] = h
            out["HTTPPort"] = p
            out["HTTPSProxy"] = h
            out["HTTPSPort"] = p
            out["HTTPSEnable"] = 1
        }
        if let user = str("ProxyUser"), let pass = str("ProxyPassword") {
            out["ProxyUser"] = user
            out["ProxyPassword"] = pass
        }
        return out
    }
}
