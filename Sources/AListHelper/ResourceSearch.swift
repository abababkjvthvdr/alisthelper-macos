import Foundation

/// 资源站搜索。
///
/// 目前接入两个站点，都是纯 JSON 接口（已验证可用）：
/// - 好搜库 `https://haosouku.com/api/search?kw=关键词`
/// - 盘搜   `https://so.252035.xyz/api/search?q=关键词`
///
/// 返回结构一致：`data.merged_by_type` 按网盘类型分组，
/// 每项含 url / password / note / datetime。
enum ResourceSearch {
    /// 一条搜索结果。
    struct Result: Identifiable, Hashable {
        let id = UUID()
        /// 网盘类型：quark / 115 / xunlei / aliyun …
        var provider: String = ""
        /// 分享链接
        var url: String = ""
        /// 提取码
        var passcode: String = ""
        /// 标题（通常带集号、清晰度）
        var title: String = ""
        /// 收录时间
        var datetime: String = ""
        /// 来源站点标识
        var site: String = ""
        /// 资源发布者的质量评分（好搜库的 evaluation.overall，没有就是 0）
        var score: Int = 0

        /// 是不是夸克分享链——只有夸克能直接转存
        var isQuark: Bool {
            provider.lowercased() == "quark"
                || url.contains("pan.quark.cn")
        }

        /// 从标题里猜「最大集号」。
        ///
        /// 资源站的标题很脏：`更新至289集 … 诛仙 第四季 更新至9集` 这种一条里混着好几部剧，
        /// 还有 `1-2季` 这种季数。所以要拿标题里所有集号的最大值，
        /// 同时把「季度」「年份」「分辨率」这些数字排除掉。
        var episodeTag: String {
            let ep = Self.maxEpisode(in: title)
            return ep > 0 ? String(ep) : ""
        }

        /// 集号解析缓存：排序比较器会对同一标题反复调用 maxEpisode，
        /// 每次调用都要构造 8 个 NSRegularExpression。1585 条结果排序时
        /// 这就是几十万次正则构造，主线程直接卡死（用户反馈「点一下就卡」）。
        /// 同一标题只算一次，后面全部命中缓存；NSCache 本身线程安全。
        private static let episodeCache: NSCache<NSString, NSNumber> = {
            let c = NSCache<NSString, NSNumber>()
            c.countLimit = 8000
            return c
        }()

        /// 标题里出现的最大集号；没有返回 0。
        static func maxEpisode(in title: String) -> Int {
            let key = title as NSString
            if let hit = episodeCache.object(forKey: key) { return hit.intValue }
            let value = computeMaxEpisode(in: title)
            episodeCache.setObject(NSNumber(value: value), forKey: key)
            return value
        }

        private static func computeMaxEpisode(in title: String) -> Int {
            let t = title
            var candidates: [Int] = []

            func collect(_ pattern: String, group: Int = 1) {
                guard let re = try? NSRegularExpression(pattern: pattern) else { return }
                let ms = re.matches(in: t, range: NSRange(t.startIndex..., in: t))
                for m in ms {
                    guard let r = Range(m.range(at: group), in: t) else { continue }
                    if let v = Int(t[r]) { candidates.append(v) }
                }
            }

            // 更新至 288 集 / 第 288 集 / 288集 / 289话 / EP05 / S01E05
            collect(#"更新至\s*(\d{1,4})"#)
            collect(#"更\s*至\s*(\d{1,4})"#)
            collect(#"第\s*(\d{1,4})\s*[集话]"#)
            collect(#"(?<![0-9A-Za-z])EP?\s*(\d{1,4})(?![0-9])"#)
            collect(#"[Ss]\d{1,2}\s*[Ee](\d{1,4})"#)
            collect(#"全\s*(\d{1,4})\s*[集话]"#)
            collect(#"(\d{1,4})\s*[集话]"#)

            // 集数区间 21-22 / 21~22：取大的那个
            if let re = try? NSRegularExpression(pattern: #"(?<![0-9])(\d{1,3})\s*[-~～]\s*(\d{1,3})(?![0-9])"#) {
                let ms = re.matches(in: t, range: NSRange(t.startIndex..., in: t))
                for m in ms {
                    guard let ra = Range(m.range(at: 1), in: t), let rb = Range(m.range(at: 2), in: t),
                          let a = Int(t[ra]), let b = Int(t[rb]) else { continue }
                    // 1-2季 这种跨度小且紧跟「季」的不算集数
                    let tail = String(t[rb.upperBound...].prefix(1))
                    if tail == "季" || tail == "部" { continue }
                    if b > a && b - a < 200 && a > 0 { candidates.append(b) }
                }
            }

            // 过滤明显是年份/分辨率/季数的数字
            let blacklist: Set<Int> = [480, 540, 720, 1080, 1440, 2160, 3600, 2023, 2024, 2025, 2026, 2027]
            return candidates
                .filter { $0 > 0 && $0 < 3000 && !blacklist.contains($0) }
                .max() ?? 0
        }

        /// 画质：4K / 1080P / 720P / 未知
        var qualityLabel: String {
            let u = title.uppercased()
            if u.contains("4K") || u.contains("2160") { return "4K" }
            if u.contains("1080") { return "1080P" }
            if u.contains("720") { return "720P" }
            return "未知"
        }

        /// 资源站里「一个分享装了多部剧」的合集包 —— 用户明确要求**永远不要**。
        ///
        /// 实测的两条真合集（就是让「完美世界」「仙逆」存错的元凶）：
        ///   `#完美世界（2024）4K 更新至289集…@guomanpindao#诛仙 第四季/最终季 (2026) 更新至9集…`
        ///   `星期一 动漫仙逆 更163集…uc: : 一斩苍穹…4K更新至14集 uc: : 成也萧河 更新14集 : 万古至尊`
        ///
        /// 判据：按分隔符（#、::、: :、uc:）切开，数「剧名 + 集数」这种条目有几个，≥2 就是合集。
        ///
        /// 为什么不用「标题太长」判断：好搜库的标题经常带一整段剧情简介，
        /// `仙逆 4K 国漫 年番 更新166集 … 乡村平凡少年王林以心中之感动…` 是**单剧**，
        /// 按长度判会把它误杀，正经资源就搜不到了。
        var isMegaPack: Bool {
            guard !title.isEmpty else { return false }
            // 1. 显式的多剧分隔：# 号、:: 双冒号、uc: :
            var s = title
            for sep in ["#", "::", "：:", ": :", "uc:", "uc：", "|"] {
                s = s.replacingOccurrences(of: sep, with: "\u{0001}")
            }
            let parts = s.components(separatedBy: "\u{0001}")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            var entries = 0
            for p in parts {
                let hasEp = p.range(of: #"更新至?\s*\d+|更\s*\d+\s*集|\d+\s*集|全\s*\d+\s*集"#,
                                    options: .regularExpression) != nil
                let hasCN = p.range(of: #"[\u{4e00}-\u{9fff}]{2,}"#, options: .regularExpression) != nil
                if hasEp && hasCN { entries += 1 }
            }
            if entries >= 2 { return true }
            // 2. 同一个标题里出现两个以上「更新至N集」= 多部剧各写了一个进度
            if title.components(separatedBy: "更新至").count - 1 > 1 { return true }
            return false
        }
    }

    /// 被截断的 JSON 抢救：在 `merged_by_type` 里把完整的对象一个个取出来。
    /// 聚合站一次回几万个字符，网络一抖就断，断点后只剩半截 —— 前面的结果都是好的。
    static func salvageObjects(_ d: Data) -> [String: Any]? {
        guard let text = String(data: d, encoding: .utf8),
              let start = text.range(of: #""merged_by_type""#),
              let open = text.range(of: "{", range: start.upperBound..<text.endIndex) else { return nil }
        let bytes = Array(text[open.lowerBound...].utf8)
        var depth = 0, inString = false, escaped = false
        var end: Int? = nil
        for (i, b) in bytes.enumerated() {
            if escaped { escaped = false; continue }
            if b == 0x5C, inString { escaped = true; continue }
            if b == 0x22 { inString.toggle(); continue }
            guard !inString else { continue }
            if b == 0x7B { depth += 1 }
            if b == 0x7D { depth -= 1; if depth == 0 { end = i; break } }
        }
        guard let end else { return nil }
        let fragment = String(decoding: bytes[0...end], as: UTF8.self)
        guard let obj = try? JSONSerialization.jsonObject(with: Data(fragment.utf8)) as? [String: Any] else { return nil }
        return ["data": ["merged_by_type": obj]]
    }

    /// 站点定义。
    struct Site: Identifiable, Equatable {
        var id: String { key }
        var key: String          // haosouku / pansou / 自定义
        var name: String
        var searchURL: (String) -> String
        /// 需要 POST JSON 的站点（盘搜）：body 由 key 生成。
        /// PanSou 只有 POST `/api/search {kw, res:"all"}` 才会把各路插件都扫一遍，
        /// GET 经常返回 502/空，量也少一大截。
        var postBody: ((String) -> [String: Any])? = nil

        /// 来源专用解析类型。普通资源站走标准 JSON；PanSoo 与 Telegram 公开预览各自有稳定格式。
        enum ParserKind: String {
            case standard
            case panSoo
            case telegram
        }

        /// 公开 Telegram 频道名（parserKind = telegram 时使用）。
        var telegramChannel: String = ""
        var parserKind: ParserKind = .standard

        /// 闭包不能自动合成，按 key 比较即可
        static func == (lhs: Site, rhs: Site) -> Bool { lhs.key == rhs.key }

        /// 内置站点。用户另外添加的站点见 `SiteStore`。
        /// 不再有「内置」：所有站点都来自 `SiteStore`，可增可删。
        /// 下面这几个只作为「第一次启动时写入的默认条目」（见 SiteStore.defaults()）。
        static let builtin: [Site] = []

        /// 内置 + 用户自定义，巡检与手动搜索都用这份。
        /// 直接读一份 UserDefaults 快照，任何线程都能调用。
        static var all: [Site] { SiteStore.customSitesSnapshot() }

        static let haoSouKu = Site(
            key: "haosouku",
            name: "好搜库",
            searchURL: { kw in
                "https://haosouku.com/api/search?kw=" +
                (kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw)
            }
        )
        /// pansearch.me：返回 `{total, data:[{content:"…链接：<a href=…>…" }]}`，链接在 HTML 文本里。
        static let panSearch = Site(
            key: "pansearch",
            name: "PanSearch",
            searchURL: { kw in
                "https://www.pansearch.me/api/search?keyword=" +
                (kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw)
            }
        )
        /// pan.l9.lc：返回 `{data:{resources:[{title, url, pan_id, ...}]}}`，夸克直链。
        static let panL9 = Site(
            key: "panl9",
            name: "L9盘搜",
            searchURL: { kw in
                "https://pan.l9.lc/api/search?kw=" +
                (kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw)
            }
        )
        static let panSou = Site(
            key: "pansou",
            name: "盘搜",
            searchURL: { _ in "https://so.252035.xyz/api/search" },
            postBody: { kw in ["kw": kw, "res": "all"] }
        )
    }

    /// 走系统代理的会话。`.shared` 在系统代理环境下会直接超时。
    static let defaultSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        return URLSession(configuration: cfg)
    }()

    /// 并发搜索所有站点，合并去重（按 url）。
    static func search(_ keyword: String,
                       sites: [Site]? = nil,
                       session: URLSession = defaultSession) async -> [Result] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return [] }

        // 站点列表要读 SiteStore（含用户自己加的资源站），在主线程取一份快照。
        let list: [Site]
        if let sites {
            list = sites
        } else {
            list = await MainActor.run { Site.all }
        }
        guard !list.isEmpty else { return [] }

        var collected: [Result] = []
        await withTaskGroup(of: [Result].self) { group in
            for site in list {
                group.addTask { await searchOne(site, kw, session: session) }
            }
            for await batch in group { collected.append(contentsOf: batch) }
        }

        // 只留夸克，按最新收录优先、链接去重；不在搜索层截断数量。
        // 资源站失效链接比例高，后面较旧的结果也可能是唯一可用分享，必须交给转存层逐个验证。
        let onlyQuark = collected.filter(\.isQuark)
        // 去重：同一 url 只留一条，按收录时间倒序
        var seen = Set<String>()
        return onlyQuark
            .sorted { $0.datetime > $1.datetime }
            .filter { seen.insert($0.url).inserted }
    }

    /// 单站搜索（调试 / 自检用：哪个站点慢、哪个站点空，一条条看）
    static func debugOne(_ site: Site, _ kw: String, session: URLSession = defaultSession) async -> Int {
        let r = await searchOne(site, kw, session: session)
        return r.count
    }

    /// 单站搜索。盘搜（PanSou）是**异步聚合**：第一次只回缓存，后面几次才把各路插件扫完。
    /// mediary-scout 的做法是「轮询到结果不再增长」才算搜完（注释里写明 0→419 条这种差距）。
    /// 我们以前只查一次就收工，所以经常拿到很少、甚至空的结果 —— 这就是「推荐里是空文件夹」的根源。
    private static func searchOne(_ site: Site, _ kw: String, session: URLSession) async -> [Result] {
        guard site.postBody != nil else {
            return await fetchOnce(site, kw, session: session)
        }
        // POST 站点：最多查 4 次，结果不再变多就停（总量上限保护，别把界面拖住）
        var best: [Result] = []
        for attempt in 0..<4 {
            let batch = await fetchOnce(site, kw, session: session)
            if batch.count > best.count { best = batch }
            // 已经够多了就别再等：界面等不起 40 秒
            if best.count >= 260 { break }
            // 后面几次不再增长 → 稳定，收工
            if attempt > 0 && batch.count <= best.count && !best.isEmpty { break }
            // 3 次没明显增长就不要第 4 次
            if attempt == 2 && best.count < 60 { break }
            try? await Task.sleep(nanoseconds: 1_800_000_000)
        }
        return best
    }

    /// PanSoo（pansoo.cn / pansoo.net）稳定返回 `{data:{resources:[...]}}`。
    /// 它含多个网盘，统一让顶层只保留夸克直链。
    private static func fetchPanSoo(_ site: Site, keyword: String, session: URLSession) async -> [Result] {
        guard let url = URL(string: site.searchURL(keyword)) else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/124 Safari/537.36", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let list = payload["resources"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            let url = (item["url"] as? String) ?? ""
            guard url.contains("pan.quark.cn") else { return nil }
            return Result(provider: "quark", url: url,
                          passcode: (item["password"] as? String) ?? "",
                          title: (item["title"] as? String) ?? "",
                          datetime: (item["updated_at"] as? String) ?? (item["created_at"] as? String) ?? "",
                          site: site.key)
        }
    }

    /// Telegram 公开频道的搜索预览：`https://t.me/s/<channel>?q=<keyword>`。
    /// 不需要 Telegram 帐号或 API key；只取公开帖子中的夸克分享链及其帖子文字作为外层标题。
    private static func fetchTelegram(_ site: Site, keyword: String, session: URLSession) async -> [Result] {
        guard !site.telegramChannel.isEmpty else { return [] }
        let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        guard let url = URL(string: "https://t.me/s/\(site.telegramChannel)?q=\(encoded)") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/124 Safari/537.36", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8) else { return [] }

        // 每条 tgme_widget_message_wrap 是一个帖子；先按帖子切开，再从该帖正文提取夸克链接。
        let blocks = html.components(separatedBy: "tgme_widget_message_wrap")
        var out: [Result] = []
        let linkRE = try? NSRegularExpression(pattern: #"https?://pan\.quark\.cn/s/[A-Za-z0-9]+(?:\?[^\s<\"]*)?"#)
        for block in blocks.dropFirst() {
            let text = block
                .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.localizedCaseInsensitiveContains(keyword) else { continue }
            guard let linkRE else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for match in linkRE.matches(in: text, range: range) {
                guard let r = Range(match.range(at: 0), in: text) else { continue }
                let share = String(text[r])
                let title = text.replacingOccurrences(of: share, with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                out.append(Result(provider: "quark", url: share, passcode: "", title: title,
                                  datetime: "", site: site.key))
            }
        }
        return out
    }

    private static func fetchOnce(_ site: Site, _ kw: String, session: URLSession) async -> [Result] {
        if site.parserKind == .telegram {
            return await fetchTelegram(site, keyword: kw, session: session)
        }
        if site.parserKind == .panSoo {
            return await fetchPanSoo(site, keyword: kw, session: session)
        }
        guard let url = URL(string: site.searchURL(kw)) else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124 Safari/537.36",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("https://\(url.host ?? "")/", forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body = site.postBody?(kw) {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }

        // 好搜库 / 盘搜这类聚合站经常会**传到一半断开**（JSON 被截断，实测 35 万字的响应断在 15 万字），
        // 以前重试 2 次还失败就直接返回空 —— 界面上就是「这个关键词没有夸克资源」，
        // 而用户自己在网页上第一个结果就是它。
        // 现在：最多试 5 次，**一拿到完整 JSON 立刻返回**（好搜库几秒就回），
        // 只有一直断的时候才用抢救出来的半截结果，最多等 20 秒，不会把界面拖死。
        var data: Data?
        var root: [String: Any]?
        for attempt in 0..<5 {
            if let (d, resp) = try? await session.data(for: req) {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200 {
                    if let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        data = d; root = obj; break
                    }
                    if root == nil, let salvaged = salvageObjects(d) {
                        data = d; root = salvaged
                        DistLog.write("search-truncated-salvaged \(site.key) \(d.count)B")
                    }
                }
            }
            if attempt < 4 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
        }
        guard data != nil, let root else { return [] }

        // pansearch.me：数据在 data[].content 里，链接是 HTML 片段
        if let list = root["data"] as? [[String: Any]], root["merged_by_type"] == nil,
           list.contains(where: { ($0["content"] as? String)?.contains("href") == true }) {
            var out: [Result] = []
            for item in list {
                guard let content = item["content"] as? String else { continue }
                let title = content.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                    .components(separatedBy: .newlines).first ?? ""
                // content 里的链接有两种写法：href="…" 或裸写的 https://pan.quark.cn/s/xxx
                // 直接用整段匹配（没有捕获组，取第 0 组）
                if let re = try? NSRegularExpression(pattern: #"https?://[^\s<>\"]+"#),
                   let m = re.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
                   let r = Range(m.range(at: 0), in: content) {
                    let u = String(content[r])
                    guard u.contains("pan.") else { continue }
                    out.append(Result(provider: providerName(from: u), url: u, passcode: "",
                                      title: title, datetime: (item["time"] as? String) ?? "",
                                      site: site.key))
                }
            }
            if !out.isEmpty { return out }
        }
        // pan.l9.lc：data.resources[]
        if let payload = root["data"] as? [String: Any],
           let list = payload["resources"] as? [[String: Any]] {
            return list.compactMap { item in
                let u = (item["url"] as? String) ?? ""
                guard !u.isEmpty else { return nil }
                return Result(provider: providerName(from: u), url: u,
                              passcode: (item["password"] as? String) ?? "",
                              title: (item["title"] as? String) ?? "",
                              datetime: (item["create_time"] as? String) ?? "",
                              site: site.key)
            }
        }

        // 标准结构：data.merged_by_type.{provider} = [{url, password, note, datetime}]
        if let payload = root["data"] as? [String: Any],
           let merged = payload["merged_by_type"] as? [String: Any] {
            var out: [Result] = []
            for (provider, rawList) in merged {
                guard let list = rawList as? [[String: Any]] else { continue }
                for item in list {
                    let u = (item["url"] as? String) ?? ""
                    guard !u.isEmpty else { continue }
                    out.append(
                        Result(
                            provider: provider,
                            url: u,
                            passcode: (item["password"] as? String) ?? "",
                            title: (item["note"] as? String) ?? "",
                            datetime: (item["datetime"] as? String) ?? "",
                            site: site.key,
                            score: Self.score(from: item)
                        )
                    )
                }
            }
            return out
        }

        // 兼容：data 直接是数组，或根上就是数组，每项至少要有 url/链接
        let raw: [[String: Any]] =
            (root["data"] as? [[String: Any]]) ??
            (root["data"] as? [String: Any]).flatMap { ($0["list"] as? [[String: Any]]) } ??
            (data.flatMap { try? JSONSerialization.jsonObject(with: $0) }).flatMap { $0 as? [[String: Any]] } ??
            []
        return raw.compactMap { item in
            let u = (item["url"] as? String) ?? (item["link"] as? String) ?? ""
            guard !u.isEmpty else { return nil }
            let provider = (item["provider"] as? String) ?? providerName(from: u)
            return Result(
                provider: provider,
                url: u,
                passcode: (item["password"] as? String) ?? (item["passcode"] as? String) ?? "",
                title: (item["note"] as? String) ?? (item["title"] as? String) ?? "",
                datetime: (item["datetime"] as? String) ?? "",
                site: site.key
            )
        }
    }

    /// 站点给的质量分：数字，或者 `evaluation.overall`。
    static func score(from item: [String: Any]) -> Int {
        if let n = item["relevance_score"] as? NSNumber { return n.intValue }
        if let e = item["evaluation"] as? [String: Any], let n = e["overall"] as? NSNumber {
            return n.intValue
        }
        return 0
    }

    /// 从链接猜网盘类型，供自定义站点没写 provider 时兜底。
    static func providerName(from url: String) -> String {
        let u = url.lowercased()
        if u.contains("pan.quark.cn") { return "quark" }
        if u.contains("115.com") { return "115" }
        if u.contains("pan.xunlei.com") { return "xunlei" }
        if u.contains("aliyundrive") || u.contains("alipan.com") { return "aliyun" }
        if u.contains("pan.uc.cn") { return "uc" }
        if u.contains("123pan") || u.contains("123684") || u.contains("123865") { return "123" }
        if u.contains("cloud.189.cn") { return "tianyi" }
        return "other"
    }

    // MARK: - 首页推荐

    /// 豆瓣条目（用 TMDB 中文资料补海报与年份）。
    struct HotItem: Identifiable, Hashable {
        var id: String = ""
        var title: String = ""
        var cover: String = ""
        var year: String = ""
        var type: String = ""
        /// 评分（0 = 未知）
        var score: Double = 0
        /// 最近更新日期（yyyy-MM-dd），没有就空
        var updated: String = ""
        /// 剧情简介（TMDB overview）
        var overview: String = ""
        /// tv / movie，点海报进详情页时要用
        var tmdbKind: String = "tv"
        /// B 站番剧 id（国内动漫才有，0 = 不是 B 站来的），详情页补「总集数 / 声优」用
        var biliSeasonId: Int = 0
        /// 风格：「原创/战斗/科幻/热血」
        var styles: String = ""
        /// 配音演员（「角色：声优」，一问一行）
        var voiceActors: String = ""
        /// 总集数（B 站详情接口给的，0 = 未知）
        var totalEpisodes: Int = 0
        /// 国内平台出处：B 站 走 `biliSeasonId`，腾讯 / 爱奇艺 / 优酷 在这里写平台名（详情页标出处用）
        var biliPlatform: String = ""

        /// B 站官方声优（「角色：声优」一行一个）→ 详情页的胶囊列表
        var castList: [String] {
            voiceActors.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .map { $0.replacingOccurrences(of: "：", with: " ") }
        }

            /// 平台条目的数字 id：B 站 = season_id，腾讯 = cid，爱奇艺 = album_id，优酷 = showId（`tmdb-` 前缀）
        var platformId: String {
            let raw = id.split(separator: "-", maxSplits: 1).map(String.init).first ?? id
            guard (raw.first.map { $0.isNumber } ?? false), biliSeasonId == 0,
                  ["腾讯视频", "爱奇艺", "优酷"].contains(biliPlatform) else { return "" }
            return raw
        }

    /// 真正给 TMDB 用的 id：`bili-46585` 这种是 B 站 id，剥掉前缀也不是 TMDB 的，返空
        var tmdbNumericId: String {
            guard biliSeasonId == 0 else { return "" }
            let raw = id.split(separator: "-", maxSplits: 1).map(String.init).first ?? id
            return (raw.first.map { $0.isNumber } ?? false) ? raw : ""
        }
    }
}

extension AnimePoster.Anime {
    /// 国内动漫（B 站海报）→ 推荐页统一卡片
    func toHotItem() -> ResourceSearch.HotItem {
        ResourceSearch.HotItem(id: id.isEmpty ? "bili-\(seasonId)-tv" : id,
                               title: title,
                               cover: cover,
                               year: year,
                               type: "动漫",
                               score: score,
                               updated: episodeHint,
                               overview: overview,
                               tmdbKind: tmdbKind.isEmpty ? "tv" : tmdbKind,
                               biliSeasonId: seasonId,
                               styles: styles,
                               voiceActors: voiceActors,
                               totalEpisodes: totalEpisodes)
    }
}

extension ResourceSearch.HotItem {
    /// 转成搜索页用的 TMDB 识别结果（推荐页点「自己选版本」时带走）。
    func tmdbItem(overview: String) -> TmdbItem {
        let parts = id.split(separator: "-", maxSplits: 1).map(String.init)
        var t = TmdbItem()
        // B 站来的没有 TMDB id：`bili-46585` 留着当关键词 id，名字用它去搜索页重新按关键词搜
        t.id = biliSeasonId > 0 ? "bili-\(biliSeasonId)" : (parts.first ?? id)
        t.name = title
        t.year = year
        t.poster = cover
        t.overview = overview
        t.rating = score
        t.updated = updated
        t.kind = tmdbKind.isEmpty ? (parts.count > 1 ? parts[1] : "tv") : tmdbKind
        return t
    }
}

extension ResourceSearch {
    /// 国内动漫榜：B 站「国创」（国产动画）排行榜**的一批**（12 条，原始顺序）。
    ///
    /// 为什么不用 TMDB：TMDB 对国产动画的热度统计基本是废的，
    /// 《凡人修仙传》《完美世界》《遮天》这些在更新的大 IP 排不进前十，
    /// 首页出来全是没听过的短剧，海报还经常是空的。
    /// B 站国创榜是真按播放算的，海报 / 集数进度 / 评分 / 简介 / 声优都是官方数据。
    ///
    /// 这里只取「原始一批」（RankHealth 自检也用）；推荐页要剔儿童向、补齐一屏，
    /// 走下面的 `animeItems`。接口与解析都在 `AnimePoster`。
    ///
    /// 失败（网络不通/接口变动）就返回空数组，由调用方退回 TMDB 的榜，不会白屏。
    static func bilibiliGuochuang(page: Int, session: URLSession = defaultSession) async -> [HotItem] {
        let list = await AnimePoster.rankList(page: page, session: session)
        return list.map { $0.toHotItem() }
    }

    /// 首页推荐：剧集（含动漫）和电影分开给，每次刷新换一批。
    ///
    /// - `page` 递增 → 点刷新就能看到新的推荐
    /// - 榜单会轮换：热度榜 → 评分榜 → 最新，同一个 page 也不同口味
    static func recommendations(page: Int, session: URLSession = defaultSession) async -> (tv: [HotItem], movie: [HotItem]) {
        if TmdbClient.hasAccess {
            let tv = await TmdbClient.shared.discover(kind: "tv", region: "CN", page: page)
                .filter { !$0.poster.isEmpty }
                .map { HotItem(id: $0.id, title: $0.name, cover: $0.poster, year: $0.year, type: "剧集") }
            let movie = await TmdbClient.shared.discover(kind: "movie", region: "CN", page: page)
                .filter { !$0.poster.isEmpty }
                .map { HotItem(id: $0.id, title: $0.name, cover: $0.poster, year: $0.year, type: "电影") }
            if !tv.isEmpty || !movie.isEmpty {
                return (tv, movie)
            }
        }
        let fallback = await doubanHotFallback(session: session)
        // 没有 TMDB 时只有一份榜单，按类型粗略拆开：有年份且不是剧名的算电影
        let movies = fallback.filter { !$0.title.contains("第") && $0.title.count <= 12 }
        return (fallback, movies)
    }

    /// 国内动漫：**B 站 + 腾讯视频 + 爱奇艺 + 优酷 四家合并**（海报都是各平台官方图，不需要 TMDB Key）。
    /// 国内剧集 / 电影：腾讯 + 爱奇艺 两家合并（B 站国创榜、优酷动漫频道里只有动漫）。
    /// 对应频道全挂才退回 TMDB。
    ///
    /// - ranking：热度 = 四家轮转（B1 腾讯1 爱奇艺1 优酷1 B2 …）；评分 / 更新时间 / 上映时间
    ///   由 `PlatformSort` 统一判断字段，拿不到该字段的平台明确沉底（不再用 0 假装数据）
    /// - page ≥ 2：各家各自往后错开几条，相当于「换一批」
    static func domesticItems(kind: Recommendations.Kind,
                              ranking: Recommendations.Ranking,
                              page: Int) async -> (items: [HotItem], fromPlatforms: Bool,
                                                   sources: [PlatformRank.Source]) {
        let all = await PlatformRank.fetchAll(kind: kind, limitPerSource: 18)
        let live = all.sources.filter { !$0.1.isEmpty }.map(\.0)
        if live.isEmpty {
            let tmdb = await categoryItems(region: .domestic, kind: kind, ranking: ranking, page: page)
            return (tmdb, false, [])
        }
        // 排序：每家内部先按规则排（缺字段的沉底），再跨平台轮转；跨平台同名去掉低可信的那条
        let sorted = all.sources.map { ($0.0, PlatformSort.sort($0.1, by: ranking)) }
        let skip = max(0, (max(1, page) - 1) * 6)
        let pageSlice = sorted.map { ($0.0, Array($0.1.dropFirst(min(skip, $0.1.count)))) }
        var merged = PlatformRank.roundRobin(pageSlice, limit: 12)
        if merged.isEmpty { merged = PlatformRank.roundRobin(sorted, limit: 12) }
        return (merged.map { $0.toHotItem() }, true, live)
    }

    /// 兼容旧调用：国内动漫
    static func animeItems(ranking: Recommendations.Ranking,
                           page: Int) async -> (items: [HotItem], fromBilibili: Bool, sources: [PlatformRank.Source]) {
        let r = await domesticItems(kind: .anime, ranking: ranking, page: page)
        return (r.items, r.fromPlatforms, r.sources)
    }

    /// 按「国内/海外 + 电影/剧集/动漫 + 排序 + 平台」取推荐。
    static func categoryItems(region: Recommendations.Region,
                              kind: Recommendations.Kind,
                              ranking: Recommendations.Ranking,
                              page: Int) async -> [HotItem] {
        // 推荐页统一走 TMDB（海报 / 评分 / 热度 / 集数都来自 TMDB，和 Infuse 同一套）。
        guard TmdbClient.hasAccess else { return [] }
        let params = Recommendations.params(region: region, kind: kind, ranking: ranking, page: page)
        var list = await TmdbClient.shared.discoverRaw(kind: kind.tmdbKind, params: params, page: page)
        // 国内动漫里剔掉儿童向（猪猪侠/喜羊羊/开心超人/哆啦A梦…）
        list = Recommendations.filter(list, region: region, kind: kind)
        // 剔完不够一页就补下一页，尽量给满
        if list.count < 15, page < 4, kind == .anime, region == .domestic {
            let more = await TmdbClient.shared.discoverRaw(kind: kind.tmdbKind,
                                                           params: params,
                                                           page: page + 1)
            list += Recommendations.filter(more, region: region, kind: kind)
        }
        // 这一批太稀疏（国内「电影」这类：中文片在 TMDB 上本来就不多，
        // 再叠「最近半年 + 平台」的条件就只剩个位数），放宽条件再补一次，
        // 让推荐页每一类都先有一整屏的海报，用户「换一批」才有东西可换。
        // 三级放宽：去掉时间窗口 → 去掉平台限制 → 连「中文」都不限（国内那类只按热度）。
        if list.count < 12, TmdbClient.hasAccess {
            func loose(_ drop: [String]) -> [String: String] {
                var p = params
                // 时间窗口的键名可能有好几个，统一按前缀去掉
                for k in p.keys where k.contains(".gte") || k.contains("_date") || k.contains("primary") {
                    if !drop.contains("__keep_date__") { p.removeValue(forKey: k); continue }
                }
                for k in drop where k != "__keep_date__" { p.removeValue(forKey: k) }
                return p
            }
            let steps: [[String]] = [
                [],
                ["with_watch_providers", "watch_region", "with_watch_monetization_types"],
                ["with_watch_providers", "watch_region", "with_watch_monetization_types",
                 "with_origin_country", "with_original_language"],
            ]
            // 第 0 步只是去掉时间窗口，地区和类型仍然保持（不然「国内电影」会混进好莱坞片子）
            for (i, drop) in steps.enumerated() where list.count < 12 {
                let extra = await TmdbClient.shared.discoverRaw(kind: kind.tmdbKind,
                                                                params: loose(drop), page: page)
                let have = Set(list.map(\.id))
                let add = (i == 0 ? extra : Recommendations.filter(extra, region: region, kind: kind))
                    .filter { !have.contains($0.id) }
                list += add
            }
        }
        return list.filter { !$0.poster.isEmpty }.map {
            HotItem(id: $0.id + "-" + kind.tmdbKind,
                    title: $0.name,
                    cover: $0.poster,
                    year: $0.year,
                    type: kind.rawValue,
                    score: $0.rating,
                    updated: $0.updated,
                    overview: $0.overview,
                    tmdbKind: kind.tmdbKind)
        }
    }

    /// 兼容旧调用：两份合并成一份。
    static func doubanHot(session: URLSession = defaultSession) async -> [HotItem] {
        let r = await recommendations(page: 1, session: session)
        return r.tv + r.movie
    }

    static func doubanHotFallback(session: URLSession) async -> [HotItem] {
        guard let url = URL(string: "https://haosouku.com/api/douban-hot") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124 Safari/537.36",
                     forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = root["data"] as? [String: Any],
              let items = d["items"] as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            let t = (item["title"] as? String) ?? ""
            guard !t.isEmpty else { return nil }
            return HotItem(
                id: String((item["id"] as? NSNumber)?.intValue ?? 0),
                title: t,
                cover: (item["cover"] as? String) ?? "",
                year: "",
                type: ""
            )
        }
    }
}
