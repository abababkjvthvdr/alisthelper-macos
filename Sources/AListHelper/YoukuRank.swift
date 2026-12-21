import Foundation

/// 优酷「动漫频道」的榜单 + 海报元数据。
///
/// 优酷没有公开的榜单 JSON 接口（PC 榜单页全部 302 到 `/ku/webhome`，`api.m.youku.com` 也解析不到），
/// 但新版页面是 SSR 的：整个频道的海报数据直接写在 HTML 里的
/// `window.__INITIAL_DATA__ = {...}`（纯 JSON，不用跑 JS，也不用 Cookie / 签名）。
/// 腾讯、爱奇艺同理——它们也都是「首屏一个请求给一页海报」的接口，所以三家都能在 App 里直接用。
///
/// 页面：`https://www.youku.com/ku/webcomic`（动漫频道）
///
/// 解析到的模块（按页面顺序）：
/// * `KU_FLIX_V_SCROLL_COMPONENT`「正在热播」        → 竖版海报 + 独播/更新标记 + 「26话全 / 更新至1279话」
/// * `FEED_DRAWER_PAGINATION` 里的分类横条（日常更新 / 即将上线 / 恋爱番…） → 竖版海报 + 更新集数
///
/// 字段对应：title → 剧名；img → **竖版海报**；hImg → 横版图；lbTexts → 集数进度；
/// desc → 一句话简介；mark.text → 「独播 / 会员」；action_value → showId。
///
/// 拿不到（断网 / 页面改版）就回空数组，调用方退回 B 站 + 腾讯 + 爱奇艺。
enum YoukuRank {

    struct Show: Identifiable, Hashable {
        var id: String = ""          // showId
        var title: String = ""
        var cover: String = ""       // 竖版海报
        var banner: String = ""      // 横版图
        var episodeHint: String = "" // 「更新至1279话」「26话全」
        var desc: String = ""
        var badge: String = ""       // 「独播」「会员」
        var section: String = ""     // 所在板块：正在热播 / 即将上线 / 每日更新…
        /// 分类（栏目）：动漫 / 电视剧 / 电影 / 综艺…（搜索接口的 `featureDTO.text`）
        var category: String = ""
        /// 这部剧出现过的所有板块下标（同 showId 的多张卡合并后，用来判断「在播放列表里」）
        var allSections: Set<String> = []
        /// 是否出现在「正在热播」这类榜单模块里（分类横条属于推荐位，不进榜）
        var inRank: Bool = true
        /// 搜索接口「动漫 · 2020 · 中国」里的年份
        var yearFromFeature: String = ""
        /// 搜索结果里给的演职员（优酷只给导演时就是导演名）
        var directedBy: String = ""
    }

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"

    /// 动漫频道首页 HTML
    static func fetchHTML(session: URLSession = .shared) async -> String? {
        guard let url = URL(string: "https://www.youku.com/ku/webcomic") else { return nil }
        var r = URLRequest(url: url)
        r.timeoutInterval = 25
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        guard let (data, resp) = try? await session.data(for: r) else { return nil }
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 频道页 → 视频列表（正在热播 + 各分类横条，按页面顺序，去重）
    static func rankList(session: URLSession = .shared) async -> [Show] {
        guard let html = await fetchHTML(session: session) else { return [] }
        return parse(html: html)
    }

    /// 从 HTML 里把 `window.__INITIAL_DATA__` 抠出来解码（页面里还混着 `undefined`，先换成 null）
    static func initialData(from html: String) -> [String: Any]? {
        guard let keyRange = html.range(of: "window.__INITIAL_DATA__") else { return nil }
        let rest = html[keyRange.upperBound...]
        guard let braceStart = rest.firstIndex(of: "{") else { return nil }
        guard let scriptEnd = rest.range(of: "</script>") else { return nil }
        var json = String(rest[braceStart..<scriptEnd.lowerBound])
        if let semi = json.lastIndex(of: ";") { json = String(json[..<semi]) }
        json = json.replacingOccurrences(of: "undefined", with: "null",
                                         options: [], range: nil)
        guard let data = json.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// 频道页 → 视频列表。同一个 showId 出现在好几个板块（正在热播 / 分类横条 / 每日更新）时
    /// 合成一条：板块名用第一个，`allSections` 记下它出现过的所有模块下标。
    ///
    /// 「在播放列表里」= 至少出现在 `playlistModules` 里（默认第 0 / 1 个模块：
    /// 轮播 + 正在热播），这样分类横条里的「同类推荐」（《沧元图》这种）不会被当成前几名。
    static func parse(html: String, playlistModules: Set<Int> = [0, 1]) -> [Show] {
        guard let root = initialData(from: html),
              let modules = root["moduleList"] as? [[String: Any]] else { return [] }
        var order: [String] = []
        var byKey: [String: Show] = [:]
        for (modIndex, module) in modules.enumerated() {
            for comp in module["components"] as? [[String: Any]] ?? [] {
                let section = (comp["title"] as? String) ?? ""
                var flat: [[String: Any]] = []
                if let items = comp["itemList"] as? [[String: Any]] {
                    flat = items
                } else if let groups = comp["itemList"] as? [[[String: Any]]] {
                    flat = groups.flatMap { $0 }
                }
                for d in flat {
                    guard var show = show(d, section: section) else { continue }
                    show.category = show.category.isEmpty ? categoryGuess(section) : show.category
                    show.allSections.insert(String(modIndex))
                    show.inRank = show.inRank || (modIndex == 1)
                    let key = show.id
                    if var exist = byKey[key] {
                        exist.allSections.formUnion(show.allSections)
                        exist.inRank = exist.inRank || show.inRank
                        if exist.cover.isEmpty { exist.cover = show.cover }
                        if exist.episodeHint.isEmpty { exist.episodeHint = show.episodeHint }
                        if exist.desc.isEmpty { exist.desc = show.desc }
                        byKey[key] = exist
                    } else {
                        show.inRank = show.inRank || (modIndex == 1)
                        byKey[key] = show
                        order.append(key)
                    }
                }
            }
        }
        return order.compactMap { byKey[$0] }.filter { show in
            show.allSections.contains { playlistModules.contains(Int($0) ?? -1) }
        }
    }

    /// 板块名 → 分类的粗略判断（频道页「正在热播」里动漫多，搜索页另有 featureDTO）
    private static func categoryGuess(_ section: String) -> String {
        // 动漫频道页里的「正在热播 / 即将上线 / 每日更新」都是动漫；
        // 只有明确写着日漫 / 新番的才特别标（方便以后按子类分开）
        if section.isEmpty { return "" }
        if section.contains("日漫") || section.contains("新番") { return "动漫" }
        return "动漫"
    }

    private static func show(_ d: [String: Any], section: String) -> Show? {
        guard let title = (d["title"] as? String)?.trimmingCharacters(in: .whitespaces), !title.isEmpty
        else { return nil }
        let img = (d["img"] as? String) ?? ""
        let showId = (d["action_value"] as? String) ?? ""
        // 广告位 / 榜单入口没有海报
        guard !img.isEmpty else { return nil }
        // 只收「点开是这部剧」的卡片：优酷分类横条里还混着综艺/活动入口（action_type 不是 JUMP_TO_SHOW）
        guard (d["action_type"] as? String) == "JUMP_TO_SHOW" else { return nil }
        let mark = d["mark"] as? [String: Any] ?? [:]
        return Show(id: showId.isEmpty ? title : showId,
                    title: title,
                    cover: https(img),
                    banner: https((d["hImg"] as? String) ?? ""),
                    episodeHint: (d["lbTexts"] as? String) ?? "",
                    desc: (d["desc"] as? String) ?? "",
                    badge: (mark["text"] as? String) ?? "",
                    section: section)
    }

    /// 按关键词搜优酷（so.youku.com 也是 SSR，`window.__INITIAL_DATA__` 里有结果）
    /// - 标题在 `action.report.trackInfo.object_title`，海报 `thumbUrl`，分类/年份 `featureDTO.text`
    static func search(keyword: String, session: URLSession = .shared) async -> [Show] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty, let enc = kw.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "https://so.youku.com/search/q_\(enc)") else { return [] }
        var r = URLRequest(url: url)
        r.timeoutInterval = 25
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: r),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8) else { return [] }
        return parseSearch(html: html)
    }

    static func parseSearch(html: String) -> [Show] {
        guard let start = html.range(of: "window.__INITIAL_DATA__"),
              let brace = html.range(of: "{", range: start.upperBound..<html.endIndex),
              let end = html.range(of: ";window.__", range: brace.upperBound..<html.endIndex) else { return [] }
        var seg = String(html[brace.lowerBound..<end.lowerBound]).replacingOccurrences(of: "undefined", with: "null")
        seg = seg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = seg.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let body = root["data"] as? [String: Any] else { return [] }
        var out: [Show] = []
        var seen = Set<String>()
        func walk(_ node: Any) {
            if let dict = node as? [String: Any] {
                if let showId = dict["showId"] as? String, !showId.isEmpty,
                   let action = dict["action"] as? [String: Any],
                   let report = action["report"] as? [String: Any],
                   let track = report["trackInfo"] as? [String: Any],
                   let title = track["object_title"] as? String, !title.isEmpty,
                   seen.insert(showId).inserted {
                    let feature = (dict["featureDTO"] as? [String: Any])?["text"] as? String ?? ""
                    // featureDTO.text 形如「动漫 · 2020 · 中国」
                    let parts = feature.components(separatedBy: " · ")
                    let info = (dict["info"] as? String) ?? ""
                    let total = (dict["episodeTotal"] as? NSNumber)?.intValue
                        ?? Int((dict["episodeTotal"] as? String) ?? "") ?? 0
                    out.append(Show(id: showId, title: title,
                                    cover: https((dict["thumbUrl"] as? String) ?? ""),
                                    banner: "",
                                    episodeHint: total > 0 ? "\(total) 集" : "",
                                    desc: info.replacingOccurrences(of: "简介：", with: ""),
                                    badge: parts.count > 1 ? String(parts[1].prefix(4)) : "",
                                    section: parts.first ?? "",
                                    category: parts.first ?? "",
                                    yearFromFeature: parts.count > 1 ? String(parts[1].prefix(4)) : "",
                                    directedBy: (track["recommend_title"] as? String).flatMap { $0.hasPrefix("导演") ? String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) : nil } ?? ""))
                }
                for v in dict.values { walk(v) }
            } else if let list = node as? [Any] {
                for v in list { walk(v) }
            }
        }
        walk(body["nodes"] ?? [:])
        return out
    }

    /// 优酷给的图是 http://，ATS 会拦，统一升 https
    private static func https(_ s: String) -> String {
        s.hasPrefix("http://") ? "https://" + s.dropFirst("http://".count) : s
    }
}
