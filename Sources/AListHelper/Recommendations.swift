import Foundation

/// 推荐榜单的分类与数据来源。
///
/// 需求：先把平台分成两大类——
///
/// | 大类 | 平台 |
/// | --- | --- |
/// | 海外 | HBO Max / Amazon Prime Video / Hulu / Paramount+ / Peacock / Crunchyroll / Viki |
/// | 国内 | 爱奇艺 / 优酷 / 腾讯视频 / bilibili |
///
/// 两类下面各自再分 电影 / 剧集 / 动漫，排序支持 热度 / 评分 / 更新时间。
/// （原来的「韩剧 / 美剧 / 日漫」是地区视角，现在改成大类视角，韩剧美剧日漫
/// 都会出现在对应大类的剧集 / 动漫里。）
///
/// 实现上不爬各平台接口，而是用 TMDB discover 按「出品国家 + 语言 + 类型」
/// 反查片单；平台筛选用 TMDB 的 watch provider（编号稳定）。
enum Recommendations {

    /// 国内 / 海外
    enum Region: String, CaseIterable, Identifiable {
        case domestic = "国内"
        case overseas = "海外"
        var id: String { rawValue }
    }

    /// 三个小类
    enum Kind: String, CaseIterable, Identifiable {
        case movie = "电影"
        case series = "剧集"
        case anime = "动漫"
        var id: String { rawValue }

        /// TMDB 的媒体类型（tv / movie）
        var tmdbKind: String { self == .movie ? "movie" : "tv" }
    }

    /// 四种排序：热度 / 评分 / 更新时间 / 上映时间
    enum Ranking: String, CaseIterable, Identifiable {
        case popular = "热度"
        case rating = "评分"
        case updated = "更新时间"
        case release = "上映时间"
        var id: String { rawValue }
    }

    /// TMDB 的在线平台。
    enum Platform: String, CaseIterable, Identifiable {
        // 海外
        case netflix = "Netflix"
        case hboMax = "HBO Max"
        case primeVideo = "Amazon Prime Video"
        case hulu = "Hulu"
        case paramount = "Paramount+"
        case peacock = "Peacock"
        case crunchyroll = "Crunchyroll"
        case viki = "Viki"
        // 国内
        case iqiyi = "爱奇艺"
        case youku = "优酷"
        case tencent = "腾讯视频"
        case bilibili = "bilibili"

        var id: String { rawValue }

        var region: Region {
            switch self {
            case .iqiyi, .youku, .tencent, .bilibili: return .domestic
            default: return .overseas
            }
        }

        /// TMDB provider 编号（watch providers 的稳定 id）
        var tmdbID: Int {
            switch self {
            case .netflix: return 8
            case .hboMax: return 1899
            case .primeVideo: return 9            // Amazon Prime Video
            case .hulu: return 15
            case .paramount: return 2616
            case .peacock: return 386
            case .crunchyroll: return 283
            case .viki: return 344
            case .iqiyi: return 337
            case .youku: return 345
            case .tencent: return 333
            case .bilibili: return 320
            }
        }

        static func all(in region: Region) -> [Platform] {
            allCases.filter { $0.region == region }
        }
    }

    /// 一次查询的完整参数。
    ///
    /// 需求（用户原话）：
    /// - 把 HBO Max / Amazon Prime Video / Hulu / Paramount+ / Peacock / Crunchyroll /
    ///   Viki / 爱奇艺 / 优酷 / 腾讯视频 / bilibili **加在一起**出一份榜；
    /// - 分两大块：国内、海外；
    /// - 每块再分 电影 / 剧集 / 动漫；
    /// - 排序可切：热度 / 评分 / 更新时间 / 上映时间。
    ///
    /// 「来源」那一行不只是说明文字：海外的榜会真的按这些平台筛
    /// （`with_watch_providers`），所以上面写的平台就是榜里实际能看到的平台，
    /// 不会出现「写着 Netflix 却没有 Netflix 的剧」这种事。
    ///
    /// 儿童向处理：
    /// - 国内动漫：猪猪侠 / 喜羊羊 / 开心超人 这类儿童剧 **不算动漫**，
    ///   用 TMDB 的 `without_genres=10762`（Kids）排掉；
    /// - 海外动漫：13- 的也保留，所以 **不加** Kids 排除。
    static func params(region: Region,
                       kind: Kind,
                       ranking: Ranking,
                       page: Int) -> [String: String] {
        var p: [String: String] = [
            "page": String(max(1, page)),
            "include_adult": "false",
        ]

        // 地区 + 语种
        switch region {
        case .domestic:
            // 国内按「出品地区 + 中文」筛（和以前一样，实测能出满一屏）。
            // **不按 TMDB 的中国区平台池筛**：实测 `watch_region=CN` + 爱奇艺/优酷/腾讯/B 站
            // 任何一个 provider id 都是 total 0（TMDB 的中国区 provider 数据是空的）。
            p["with_origin_country"] = "CN|TW|HK"
            p["with_original_language"] = "zh"
        case .overseas:
            p["with_origin_country"] = "US|GB|CA|AU|KR|JP|FR|DE|ES"
            p["with_original_language"] = "en|ja|ko|fr|de|es"
        }

        // 平台：只留「这些平台上能直接看（包月）」的片子。
        // 只对海外加：TMDB 的中国区平台收录基本是空的，国内加了直接 0 条。
        if region == .overseas {
            let providers = Platform.all(in: .overseas).map { String($0.tmdbID) }
            p["watch_region"] = "US"
            p["with_watch_providers"] = providers.joined(separator: "|")
            p["with_watch_monetization_types"] = "flatrate"
        }

        // 类型
        switch kind {
        case .anime:
            p["with_genres"] = "16"
            if region == .domestic {
                // 儿童向（猪猪侠 / 喜羊羊 / 开心超人）不算动漫；海外 13- 不排
                p["without_genres"] = "10762"
            }
        case .movie:
            p["without_genres"] = "16,10402"   // 动画电影/音乐纪录片不算电影
        case .series:
            // 动画 / 新闻 / 真人秀（《你好，星期六》这种综艺）都不算剧集
            p["without_genres"] = "16,10763,10764"
        }

        // 排序（四个都按 TMDB 自己的字段排，保证同一次排序出来的就是那个维度）
        switch ranking {
        case .popular:
            // 热度：TMDB 的 popularity（现在最火的），不加时间窗口 ——
            // 加了「近半年上线」在小类里经常凑不满一屏，看起来像只有 12 个。
            p["sort_by"] = "popularity.desc"
        case .rating:
            // 评分：按平均分降序；门槛放到 50 票，避免刚上线几票的片霸榜
            p["sort_by"] = "vote_average.desc"
            p["vote_count.gte"] = "50"
            p["vote_average.gte"] = "6"
        case .updated:
            // 更新时间：按「最后一集播出 / 最近上线」排，正在更新的排前面
            p["sort_by"] = kind == .movie ? "primary_release_date.desc" : "first_air_date.desc"
            if kind == .movie { p["primary_release_date.lte"] = today() }
            else { p["last_air_date.gte"] = recentWindow(90); p["first_air_date.lte"] = today() }
        case .release:
            p["sort_by"] = kind == .movie ? "primary_release_date.desc" : "first_air_date.desc"
        }
        return p
    }

    private static func today() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    /// N 天前的日期（更新时间榜用来取「最近还在播」的剧）
    private static func recentWindow(_ days: Int = 180) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let d = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        return f.string(from: d)
    }

    /// 儿童向关键词（国内儿童剧，不算动漫）。海外 13- 的不过滤。
    static let childKeywords = ["猪猪侠", "喜羊羊", "开心超人", "熊出没", "大头儿子",
                                        "熊出没", "巴啦啦", "小伶", "汪汪队", "宝宝巴士",
                                        "哆啦A梦", "樱桃小丸子", "蜡笔小新", "猫和老鼠"]

    /// 这个名字算不算儿童向（B 站榜也用同一套关键词）
    static func isChildish(_ name: String) -> Bool {
        childKeywords.contains { name.contains($0) }
    }

    /// 结果后处理：国内动漫里把儿童向剔掉。
    static func filter(_ items: [TmdbItem], region: Region, kind: Kind) -> [TmdbItem] {
        guard kind == .anime, region == .domestic else { return items }
        return items.filter { it in
            let name = it.name + it.originalName
            return !childKeywords.contains { name.contains($0) }
        }
    }
}
