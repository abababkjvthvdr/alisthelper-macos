import Foundation

/// 资源中心的配置与状态：夸克登录态、追更列表、转存目录。
/// 全部落在 UserDefaults（key 前缀 rc.），跟现有 App 设置互不干扰。
@MainActor
final class ResourceCenter: ObservableObject {
    static let shared = ResourceCenter()

    private let defaults = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard

    // MARK: - 夸克登录态

    /// 夸克 cookie（扫码或手动粘贴后保存）。
    @Published private(set) var quarkCookie: String = ""
    /// 夸克账号标识（__uid），用于展示。
    @Published private(set) var quarkUid: String = ""

    var isQuarkConnected: Bool { !quarkCookie.isEmpty }

    /// 巡检期间临时标记「以前转过、但没有带来新集」的链接，
    /// 让 TransferService 排序时跳过它们、自动换资源站上新发的分享。
    /// 只影响当前这一轮，跑完就清掉。
    var previouslyUsedURLs: Set<String> = []

    // MARK: - 转存目录

    /// 两个固定目录：**剧集**（电视剧和动漫合并，改名规则本来就一样）和 **电影**。
    ///
    /// 以前还分「动漫」，用户要求合并——动漫单独一个目录没有意义，
    /// 改名规则、目录结构完全一致，混着放反而更整齐。
    /// 旧数据里存过 `"动漫"` 的追更项会在解码时自动映射到「剧集」。
    enum MediaFolder: String, CaseIterable, Identifiable {
        case tv = "剧集"
        case movie = "电影"
        var id: String { rawValue }

        /// 兼容老数据：`动漫` → `剧集`
        static func fromStored(_ raw: String) -> MediaFolder {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let f = MediaFolder(rawValue: s) { return f }
            // 口语说法也认：`电视剧`/`美剧`/`国产剧`/`韩剧` 都归剧集
            if s.contains("电影") || s.lowercased() == "movie" || s.lowercased() == "movies" { return .movie }
            if s == "动漫" || s.lowercased() == "anime" { return .tv }
            if s == "电视剧" || s == "美剧" || s == "韩剧" || s == "日剧" || s == "国产剧" || s == "番剧" { return .tv }
            return .tv
        }
    }

    /// 根目录的夸克 fid（默认 0 = 根）。
    @Published var rootFid: String = "0"

    // MARK: - 追更列表

    /// 一部被追更的剧。
    struct Watch: Identifiable, Codable, Hashable {
        var id = UUID()
        /// 展示用剧名
        var title: String = ""
        /// 搜索关键词（通常等于剧名）
        var keyword: String = ""
        /// 分类
        var folder: String = MediaFolder.tv.rawValue
        /// 最近一次成功转存的集号，避免重复转存
        var lastEpisode: String = ""
        /// 最近一次检查时间
        var checkedAt: Date = .distantPast
        /// TMDB 海报（点「获取」时记下的那部）
        var poster: String = ""
        /// 记录在案的最大集号（含历史合集里看到的），用来判断是否真的更新了
        var maxSeen: Int = 0
        /// 上次报错信息，界面上直接显示
        var lastError: String = ""
        /// 已经转存过的分享链，避免重复
        var seenUrls: [String] = []
        /// 最近一次保存成功时实际用的那条分享链接。
        /// 巡检时优先检查它有没有新集，没更新/失效再自动全站搜索兜底。
        var lastShareURL: String = ""
        /// 已作废的分享链：被夸克封禁（违规内容 41010）或明确失效的。
        ///
        /// 用户的要求：「遇到违规先把那条链接拉黑，自动换别的」。
        /// 以前这种链接只当普通错误重试，一条违规链就能把追更卡死几十轮
        /// —— 仙逆就是这样：34 条链接全撞「文件涉及违规内容」，从来没成功过。
        /// 记在这里以后再也不碰它，省得每次巡检都白转一圈。
        var deadUrls: [String] = []
        /// 打开开关才参与定时巡检
        var enabled: Bool = true
        /// 这是电影吗（true 电影 / false 剧集）。
        /// 光看 `folder` 不够：之前所有追更项都被写成「剧集」，
        /// 靠 TMDB 拿到的 tv/movie、「剧名 (年份)」这种电影写法、
        /// 或者真正落在磁盘上的 剧集/电影 目录来定。
        var isMovie: Bool = false

        /// 库分类：学过就看 `isMovie`；没学过才用手动选的分类。
        /// 学过的结论一律以 isMovie 为准，别让残留的 folder 值反过来把电影当剧集保存。
        var mediaFolder: MediaFolder {
            folderWasLearned ? (isMovie ? .movie : .tv) : MediaFolder.fromStored(folder)
        }
        /// `isMovie` 是学出来的（不是靠 folder 字段猜的）
        var folderWasLearned: Bool = false

        /// 这条追更是不是「因为手动链接才建出来的」。
        /// 用户删掉手动链接以后，这种追更项要一起消失，
        /// 否则定时巡检还会继续推「《某某》已是最新」——这就是幽灵推送。
        /// 真正的追更（搜索/热门里加的）或者巡检自己跑过一次转存的，会被标成 false。
        var manualLinkOwned: Bool = false

        /// 手动标记「已观看」的集号区间：这段不补转存、巡检也不补。
        /// 例如一部剧已经更新到 200 集，用户看到 199 集，就填 1–199 并打勾，
        /// 之后巡检只补 200 及以后的；没打勾就照常从第一集补齐。
        var watchedFrom: Int? = nil
        var watchedTo: Int? = nil
        /// 「已观看」左边的勾：勾上才生效
        var watchedEnabled: Bool = false
        /// 已观看的季号（nil = 不分季）
        var watchedSeason: Int? = nil
        /// 电影用：已观看的第几部（`1,2,5`）
        var watchedPartsText: String = ""

        /// 电影：这一部是不是看过了
        func isPartWatched(_ part: Int) -> Bool {
            guard watchedEnabled else { return false }
            return Self.parseParts(watchedPartsText).contains(part)
        }

        static func parseParts(_ text: String) -> Set<Int> {
            Set(text.split(whereSeparator: { ",，、 .;；|/\t".contains($0) })
                     .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) })
        }

        /// 已观看区间（没打勾、或填反了就是 nil）。
        /// 只填起 = 从第一集到这一集；只填止 = 从这一集往后全算已观看；填一个数 = 只那一集。
        var watchedRange: ClosedRange<Int>? {
            guard watchedEnabled else { return nil }
            // 勾了但没填：全都不用补（用户就是想说「这部我看完了」）
            if watchedFrom == nil && watchedTo == nil { return 1...Int.max }
            switch (watchedFrom, watchedTo) {
            case let (a?, b?) where a <= b: return a...b
            case let (a?, b?) where a > b: return b...a
            case let (a?, nil): return 1...a
            case let (nil, b?): return b...Int.max
            default: return nil
            }
        }

        /// 已观看区间怎么念（「第 1–199 集」/「第 200 集以后」）
        /// 只打勾、没填数字：当成「全都看过」，所以一段都不补。
        var watchedRangeText: String {
            let pre = (watchedSeason.map { "第 \($0) 季" }) ?? ""
            if watchedEnabled, watchedFrom == nil, watchedTo == nil { return pre.isEmpty ? "全部" : "\(pre)全部" }
            guard let r = watchedRange else { return "" }
            if r.upperBound == Int.max { return "\(pre)第 \(r.lowerBound) 集以后" }
            if r.lowerBound == r.upperBound { return "\(pre)只第 \(r.lowerBound) 集" }
            return "\(pre)第 \(r.lowerBound)–\(r.upperBound) 集"
        }

        private enum CodingKeys: String, CodingKey {
            case id, title, keyword, folder, lastEpisode, checkedAt, poster, maxSeen, lastError, seenUrls, lastShareURL, enabled, isMovie, folderWasLearned, watchedFrom, watchedTo, watchedEnabled, watchedSeason, watchedPartsText, manualLinkOwned
        }

        init() {}

        init(id: UUID = UUID(), title: String = "", keyword: String = "",
             folder: String = MediaFolder.tv.rawValue, lastEpisode: String = "",
             checkedAt: Date = .distantPast, poster: String = "", maxSeen: Int = 0,
             lastError: String = "", seenUrls: [String] = [], enabled: Bool = true,
             isMovie: Bool = false, folderWasLearned: Bool = false,
             watchedFrom: Int? = nil, watchedTo: Int? = nil, watchedEnabled: Bool = false) {
            self.id = id
            self.title = title
            self.keyword = keyword
            self.folder = folder
            self.lastEpisode = lastEpisode
            self.checkedAt = checkedAt
            self.poster = poster
            self.maxSeen = maxSeen
            self.lastError = lastError
            self.seenUrls = seenUrls
            self.enabled = enabled
            self.isMovie = isMovie
            self.folderWasLearned = folderWasLearned
            self.watchedFrom = watchedFrom
            self.watchedTo = watchedTo
            self.watchedEnabled = watchedEnabled
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            keyword = try c.decodeIfPresent(String.self, forKey: .keyword) ?? ""
            folder = try c.decodeIfPresent(String.self, forKey: .folder) ?? MediaFolder.tv.rawValue
            lastEpisode = try c.decodeIfPresent(String.self, forKey: .lastEpisode) ?? ""
            checkedAt = try c.decodeIfPresent(Date.self, forKey: .checkedAt) ?? .distantPast
            poster = try c.decodeIfPresent(String.self, forKey: .poster) ?? ""
            maxSeen = try c.decodeIfPresent(Int.self, forKey: .maxSeen) ?? 0
            lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
            seenUrls = try c.decodeIfPresent([String].self, forKey: .seenUrls) ?? []
            lastShareURL = try c.decodeIfPresent(String.self, forKey: .lastShareURL) ?? ""
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            isMovie = try c.decodeIfPresent(Bool.self, forKey: .isMovie) ?? false
            folderWasLearned = try c.decodeIfPresent(Bool.self, forKey: .folderWasLearned) ?? false
            watchedFrom = try c.decodeIfPresent(Int.self, forKey: .watchedFrom)
            watchedTo = try c.decodeIfPresent(Int.self, forKey: .watchedTo)
            watchedSeason = try c.decodeIfPresent(Int.self, forKey: .watchedSeason)
            watchedPartsText = try c.decodeIfPresent(String.self, forKey: .watchedPartsText) ?? ""
            watchedEnabled = try c.decodeIfPresent(Bool.self, forKey: .watchedEnabled) ?? false
            manualLinkOwned = try c.decodeIfPresent(Bool.self, forKey: .manualLinkOwned) ?? false
        }
    }

    @Published private(set) var watches: [Watch] = []

    /// 用户手动维护的夸克分享。电影与剧集分开保存；剧集链接同时成为该追更项的固定来源。
    struct ManualShare: Identifiable, Codable, Hashable {
        var id = UUID()
        var title: String
        var url: String
        /// 以字符串存，避免 MediaFolder 编码变化导致反序列化失败
        var folderRaw: String = MediaFolder.tv.rawValue
        var createdAt: Date = Date()
        var lastImportedAt: Date? = nil
        var lastError: String = ""
        /// TMDB 海报：追更列表和手动链接列表都要显示封面
        var poster: String = ""
        /// 「已观看」区间（勾选才生效）：这段不补、巡检也不补，只存之后的新集
        var watchedFrom: Int? = nil
        var watchedTo: Int? = nil
        var watchedEnabled: Bool = false
        /// 已观看的季号（nil = 不分季）：「第 2 季 第 5–12 集 已观看」
        var watchedSeason: Int? = nil
        /// 电影用：已观看的「第几部」，例如 `1,2,5`
        var watchedPartsText: String = ""
        /// 保存方式（all / only / from / range）+ 原文：卡片里可以改，更新和巡检都按它执行
        var saveModeRaw: String = "all"
        var saveTextRaw: String = ""
        var saveModeEnum: TransferService.EpisodePick.Mode {
            switch saveModeRaw {
            case "only": return .only
            case "from": return .from
            case "range": return .range
            default: return .all
            }
        }
        var saveTextText: String { saveTextRaw }

        var folder: MediaFolder { MediaFolder.fromStored(folderRaw) }

        enum CodingKeys: String, CodingKey {
            case id, title, url, folderRaw, createdAt, lastImportedAt, lastError,
                 poster, watchedFrom, watchedTo, watchedEnabled, watchedSeason, watchedPartsText,
                 saveModeRaw, saveTextRaw
        }

        init(title: String, url: String, folder: MediaFolder) {
            self.title = title
            self.url = url
            self.folderRaw = folder.rawValue
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
            folderRaw = try c.decodeIfPresent(String.self, forKey: .folderRaw) ?? MediaFolder.tv.rawValue
            createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
            lastImportedAt = try c.decodeIfPresent(Date.self, forKey: .lastImportedAt)
            lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
            poster = try c.decodeIfPresent(String.self, forKey: .poster) ?? ""
            watchedFrom = try c.decodeIfPresent(Int.self, forKey: .watchedFrom)
            watchedTo = try c.decodeIfPresent(Int.self, forKey: .watchedTo)
            watchedSeason = try c.decodeIfPresent(Int.self, forKey: .watchedSeason)
            watchedPartsText = try c.decodeIfPresent(String.self, forKey: .watchedPartsText) ?? ""
            saveModeRaw = try c.decodeIfPresent(String.self, forKey: .saveModeRaw) ?? "all"
            saveTextRaw = try c.decodeIfPresent(String.self, forKey: .saveTextRaw) ?? ""
            watchedEnabled = try c.decodeIfPresent(Bool.self, forKey: .watchedEnabled) ?? false
        }

        /// 已观看区间（没勾选就是 nil）。
        var watchedRange: ClosedRange<Int>? {
            guard watchedEnabled else { return nil }
            if watchedFrom == nil && watchedTo == nil { return 1...Int.max }
            switch (watchedFrom, watchedTo) {
            case let (a?, b?) where a <= b: return a...b
            case let (a?, b?) where a > b: return b...a
            case let (a?, nil): return 1...a
            case let (nil, b?): return b...Int.max
            default: return nil
            }
        }

        var watchedRangeText: String {
            let pre = (watchedSeason.map { "第 \($0) 季" }) ?? ""
            if watchedEnabled, watchedFrom == nil, watchedTo == nil { return pre.isEmpty ? "全部" : "\(pre)全部" }
            guard let r = watchedRange else { return "" }
            if r.upperBound == Int.max { return "\(pre)第 \(r.lowerBound) 集以后" }
            if r.lowerBound == r.upperBound { return "\(pre)只第 \(r.lowerBound) 集" }
            return "\(pre)第 \(r.lowerBound)–\(r.upperBound) 集"
        }
    }

    @Published private(set) var manualShares: [ManualShare] = []

    /// 一次转存记录。日报、媒体库都读这份。
    struct TransferRecord: Identifiable, Codable, Hashable {
        var id = UUID()
        var title: String = ""
        var episode: String = ""
        var folder: String = ""
        var url: String = ""
        /// 画面质量粗略判断：4K / 1080P / 未知
        var quality: String = ""
        var at: Date = Date()
        /// 手动 or 自动追更
        var automatic: Bool = false
        var poster: String = ""
    }

    /// 最近的转存记录（新的在前）。
    @Published private(set) var history: [TransferRecord] = []

    // MARK: - 搜索历史 / 跨界面事件

    /// 最近搜过的关键词（新的在前，最多 20 条）。
    @Published private(set) var recentKeywords: [String] = []

    /// 搜索结果里点了「打开设置」，让资源中心窗口切到设置页。
    /// 用 NotificationCenter 解耦：内核窗口里的搜索栏和独立窗口都可能发。
    static let openSettingsNote = Notification.Name("rc.openSettings")

    init() {
        quarkCookie = defaults.string(forKey: Keys.cookie) ?? ""
        quarkUid = defaults.string(forKey: Keys.uid) ?? ""
        recentKeywords = defaults.stringArray(forKey: Keys.recent) ?? []
        if let data = defaults.data(forKey: Keys.watches),
           let list = try? JSONDecoder().decode([Watch].self, from: data) {
            // 老的「动漫」目录合并到「剧集」
            watches = list.map { w in
                var copy = w
                copy.folder = MediaFolder.fromStored(w.folder).rawValue
                return copy
            }
        }
        if let data = defaults.data(forKey: Keys.manualShares),
           let list = try? JSONDecoder().decode([ManualShare].self, from: data) {
            manualShares = list
        }
        backfillManualWatches()
        if let data = defaults.data(forKey: Keys.history),
           let list = try? JSONDecoder().decode([TransferRecord].self, from: data) {
            history = list
        }
    }

    /// 记录一次搜索，供搜索框下拉建议使用。
    func rememberKeyword(_ kw: String) {
        let k = kw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        var list = recentKeywords.filter { $0 != k }
        list.insert(k, at: 0)
        if list.count > 20 { list = Array(list.prefix(20)) }
        recentKeywords = list
        defaults.set(list, forKey: Keys.recent)
    }

    func forgetKeyword(_ kw: String) {
        recentKeywords.removeAll { $0 == kw }
        defaults.set(recentKeywords, forKey: Keys.recent)
    }

    // MARK: - 写入

    func setQuark(cookie: String, uid: String) {
        quarkCookie = cookie
        quarkUid = uid
        defaults.set(cookie, forKey: Keys.cookie)
        defaults.set(uid, forKey: Keys.uid)
    }

    func clearQuark() {
        quarkCookie = ""
        quarkUid = ""
        defaults.removeObject(forKey: Keys.cookie)
        defaults.removeObject(forKey: Keys.uid)
    }

    // MARK: - 剧集 / 电影 判定

    /// 名字里带年份的「电影写法」：`七宗罪 (1995)`、`流浪地球【2019】`。
    /// 转存的剧名目录故意不带年份（改名时年份会去掉），所以带年份的多半是电影。
    static func looksLikeMovieName(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [#"[(（\[【]\s*(19|20)\d{2}\s*[)）\]】]"#, #"\.(19|20)\d{2}\."#]
        for p in patterns where t.range(of: p, options: .regularExpression) != nil { return true }
        return false
    }

    /// 用 TMDB 确认这是电影还是剧集（tv / movie）。
    ///
    /// 国内网络经常连不上 api.themoviedb.org，顺序是：
    /// 1. 先看本地缓存（按剧名存下上次的结论，断网也能用）
    /// 2. tv / movie 两边都搜，**两边都搜到就不算数**——像「七宗罪」这种
    ///    同名电影和剧集都存在的，选了谁都是瞎猜，交给磁盘和文件名判断
    /// 3. 结论写进缓存
    static func tmdbKind(for title: String) async -> String? {
        let key = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        // 旧版本把「同名剧集 + 电影」（如《东京复仇者》）一律缓存成 movie，
        // 一次性清掉 movie 缓存，让修正后的同名判定重新生效。
        let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        if !d.bool(forKey: "rc.tmdbKindCache.sameNameFix.v2") {
            var c = tmdbKindCache()
            for (k, v) in c where v == "movie" { c.removeValue(forKey: k) }
            saveTmdbKindCache(c)
            d.set(true, forKey: "rc.tmdbKindCache.sameNameFix.v2")
        }
        if let cached = tmdbKindCache()[key] { return cached }

        let searched = await tmdbSearchKind(for: key)
        if let kind = searched {
            var c = tmdbKindCache(); c[key] = kind; saveTmdbKindCache(c)
        }
        return searched
    }

    /// 实际去 TMDB 搜：真搜过（拿到结果）才返回结论，断网/超时返回 nil。
    private static func tmdbSearchKind(for title: String) async -> String? {
        guard TmdbClient.hasAccess else { return nil }
        // 中文名搜不到时（TMDB 里常只有英文名），再拿英文名试一次
        var tv = await TmdbClient.shared.search(title, kind: "tv")
        var movie = await TmdbClient.shared.search(title, kind: "movie")
        if tv.isEmpty && movie.isEmpty {
            let alt = Self.englishHint(for: title)
            if let alt, alt != title {
                tv = await TmdbClient.shared.search(alt, kind: "tv")
                movie = await TmdbClient.shared.search(alt, kind: "movie")
            }
        }
        // 网络不通时两边都是空，别当成「没有」缓存下来
        guard !tv.isEmpty || !movie.isEmpty else { return nil }
        func norm(_ s: String) -> String {
            TimedRename.cleanShow(s)
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "：", with: "")
                .replacingOccurrences(of: ":", with: "")
                .lowercased()
        }
        let want = norm(title)
        guard !want.isEmpty else { return nil }
        func best(_ items: [TmdbItem]) -> TmdbItem? {
            if let exact = items.first(where: { norm($0.name) == want || norm($0.originalName) == want }) { return exact }
            return items.first(where: { let n = norm($0.name); return n.hasPrefix(want) || want.hasPrefix(n) })
        }
        let tvHit = best(tv), movieHit = best(movie)
        switch (tvHit, movieHit) {
        case let (t?, nil):  return t.kind
        case let (nil, m?):  return m.kind
        case (nil, nil):     return nil
        case (_?, _?):
            // 两边都有（同名剧集 + 同名电影，如《东京复仇者》tv/105009 与 movie/698201）：
            // 以前先看 movie 是否同名 → 永远判成电影，把剧集误存进「电影」。
            // 现在只有标题本身带电影特征才判 movie，否则默认 tv（本 App 以连载剧集为主，
            // 同名电影多半是剧场版 / 真人版）。
            let mt = TimedRename.cleanMovieName(title)
            let isMovieWord = mt.contains("电影") || mt.contains("剧场版") || mt.contains("movie")
            if isMovieWord { return "movie" }
            return "tv"
        }
    }

    /// 「类型明确无歧义」的 TMDB 判定：同名既有剧集又有电影时返回 nil，
    /// 让调用方保留用户自己选的分类，不被同名另一半顶掉。
    static func tmdbKindConfident(for title: String) async -> String? {
        guard TmdbClient.hasAccess else { return nil }
        let key = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let searched = await tmdbSearchKind(for: key)
        // 同名 tv 与 movie 都存在：判不准，不覆盖用户选择
        let tv = await TmdbClient.shared.search(key, kind: "tv")
        let movie = await TmdbClient.shared.search(key, kind: "movie")
        func norm(_ s: String) -> String {
            TimedRename.cleanShow(s)
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "：", with: "")
                .replacingOccurrences(of: ":", with: "")
                .lowercased()
        }
        let want = norm(key)
        func hit(_ items: [TmdbItem]) -> Bool {
            items.contains { norm($0.name) == want || norm($0.originalName) == want }
        }
        if hit(tv) && hit(movie) { return nil }
        return searched
    }

    private static let tmdbKindCacheKey = "rc.tmdbKindCache"

    static func tmdbKindCache() -> [String: String] {
        let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        return d.dictionary(forKey: tmdbKindCacheKey) as? [String: String] ?? [:]
    }

    static func saveTmdbKindCache(_ map: [String: String]) {
        let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        d.set(map, forKey: tmdbKindCacheKey)
    }

    /// 同一部剧可能用过的名字（追更项里的、缓存里记过的），整理目录时挨个试。
    func alternateNames(for title: String) -> [String] {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = Self.normalizeForKind(t)
        var out: [String] = []
        for w in watches where w.title == t || w.keyword == t || Self.normalizeForKind(w.title) == bare {
            out.append(w.title)
            if w.title != t { out.append(t) }
        }
        // TMDB 缓存里如果是「名字 → tv/movie」，年份可能不一样，把带年份的写法也补上
        for k in Self.tmdbKindCache().keys where Self.normalizeForKind(k) == bare {
            out.append(k)
        }
        return out
    }

    /// 记下「老名字 → TMDB 正式名字」，磁盘整理完把追更项也改成正式名字。
    static func rememberTitle(_ old: String, tmdb new: String) {
        guard old != new else { return }
        let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        var m = d.dictionary(forKey: "rc.titleRename") as? [String: String] ?? [:]
        m[old] = new
        d.set(m, forKey: "rc.titleRename")
    }

    /// 把追更项的名字换成整理后的正式名字（剧名/片名都跟着 TMDB 走）。
    func adoptRenamedTitles() {
        let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        guard let m = d.dictionary(forKey: "rc.titleRename") as? [String: String], !m.isEmpty else { return }
        for (old, new) in m where old != new {
            if let w = watches.first(where: { $0.title == old || $0.keyword == old }) {
                updateWatch(id: w.id) { $0.title = new }
            }
        }
        d.removeObject(forKey: "rc.titleRename")
    }

    /// 直接学一部是电影还是剧集（磁盘整理时知道了就顺手记下）。
    func learnMediaKind(title: String, isMovie: Bool) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        Self.rememberKind(t, isMovie: isMovie)
        // 这一部如果正在追，追更项也跟着改
        let base = TimedRename.cleanShow(t)
        if let w = watches.first(where: { $0.title == t || $0.keyword == t || $0.title == base || $0.keyword == base }) {
            updateWatch(id: w.id) {
                $0.isMovie = isMovie
                $0.folderWasLearned = true
                $0.folder = (isMovie ? MediaFolder.movie : MediaFolder.tv).rawValue
            }
        }
    }

    static func rememberKind(_ title: String, isMovie: Bool) {
        var c = tmdbKindCache()
        c[title.trimmingCharacters(in: .whitespacesAndNewlines)] = isMovie ? "movie" : "tv"
        saveTmdbKindCache(c)
    }

    /// 从文件名里的英文名（`The.East.Palace.S01E01.2026...`）取一个 TMDB 能搜的关键词。
    /// 中文名在 TMDB 里常常查不到，而网盘里的文件名基本都带英文名。
    static func englishHint(for title: String) -> String? {
        let stem = (title as NSString).deletingPathExtension
        guard stem.range(of: "[A-Za-z]{3,}", options: .regularExpression) != nil else { return nil }
        let stop: Set<String> = ["s01", "s02", "s03", "1080p", "2160p", "720p", "h264", "h265", "x264", "x265",
                                 "web", "webrip", "webdl", "bluray", "hdr", "dv", "aac", "ac3", "ddp", "truehd",
                                 "10bit", "60fps", "hq", "panweb", "proper", "repack"]
        var words: [String] = []
        for raw in stem.split(whereSeparator: { $0 == "." || $0 == "_" || $0 == " " }) {
            let w = String(raw)
            let low = w.lowercased()
            if low.range(of: #"^s\d{1,2}e\d{1,4}$"#, options: .regularExpression) != nil { break }
            if low.range(of: #"^(19|20)\d{2}$"#, options: .regularExpression) != nil { break }
            if stop.contains(low) { break }
            guard w.range(of: #"^[A-Za-z][A-Za-z0-9'\-]*$"#, options: .regularExpression) != nil else { break }
            words.append(w)
            if words.count >= 5 { break }
        }
        return words.count >= 2 ? words.joined(separator: " ") : nil
    }

    /// 名字一看就是剧集：带季/集标记。
    /// 追更记忆：这部剧上次是从哪个分享转的。
    /// 下次巡检如果它没带来新集（分享取消/不再更新），就把它排到最后，优先试新的链接；
    /// 新链接补上的集数会落进同一个剧文件夹里（按集号合并，重复的自动删掉）。
    static func rememberShareURL(_ url: String, for title: String) {
        guard !url.isEmpty else { return }
        var m = UserDefaults.standard.dictionary(forKey: "rc.lastShareURL") as? [String: String] ?? [:]
        m[title] = url
        UserDefaults.standard.set(m, forKey: "rc.lastShareURL")
    }

    static func lastShareURL(for title: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: "rc.lastShareURL") as? [String: String])?[title]
    }

    static func looksLikeSeriesName(_ title: String) -> Bool {
        title.range(of: #"(?i)(s\d{1,2}\s*e\d{1,4}|第\s*\d+\s*[集话話季]|season\s*\d|全集|更新至|共\s*\d+\s*集)"#,
                    options: .regularExpression) != nil
    }

    /// 名字一看就是电影：带分辨率/片源/编码这类电影写法。
    static func looksLikeMovieFile(_ title: String) -> Bool {
        title.range(of: #"(?i)(blu-?ray|web-?dl|webrip|bdrip|hdtv|remux|h\.?26[45]|x26[45]|[48]k|2160p|1080p|720p|\b(19|20)\d{2}\b)"#,
                    options: .regularExpression) != nil
    }

    /// 学一下这一部是电影还是剧集：TMDB 优先，其次看名字写法。
    /// 学到就写进追更项，不占额外字段，离线也记得住。
    @discardableResult
    func refineMediaType(id: UUID) async -> Bool {
        guard let w = watches.first(where: { $0.id == id }) else { return false }
        // 用户手动选过分类就一直照办：选电影按电影规则走，选剧集按剧集规则走。
        // TMDB 同名条目（如《东京复仇者》既有 tv 又有 movie）不参与覆盖。
        if w.folderWasLearned { return w.mediaFolder == .movie }
        let movie: Bool
        if let kind = await Self.tmdbKind(for: w.title) {
            movie = (kind == "movie")
        } else if let onDisk = await confirmFromDisk(id: id) {
            // TMDB 连不上：文件实际落在哪个目录就是哪个
            return onDisk
        } else {
            // 都没有：名字写法兜底（带季集标记的就是剧集，带年份/片源的是电影）
            if Self.looksLikeSeriesName(w.title) { movie = false }
            else if Self.looksLikeMovieName(w.title) || Self.looksLikeMovieFile(w.title) { movie = true }
            else { return w.mediaFolder == .movie }
        }
        updateWatch(id: id) {
            $0.isMovie = movie; $0.folderWasLearned = true
            $0.folder = (movie ? MediaFolder.movie : MediaFolder.tv).rawValue
        }
        return movie
    }

    /// 网盘里的正式目录名：`鬼谜东宫 (2026)`、`七宗罪 (1995)`。
    ///
    /// 转存前必须先把名字定下来——这就是「保存下来文件夹名字就是对的」那一步：
    /// 1. 名字已经是 `剧名 (年份)` 且 TMDB 认得，直接用
    /// 2. TMDB 搜得到，用 TMDB 的正式名
    /// 3. TMDB 搜不到（断网/冷门），用去掉标记的剧名（`鬼丨谜D宫` 这种乱码也不会被用）
    func resolvedFolderName(_ raw: String, kind: Bool?) async -> String {
        let cleaned = TransferService.normalizeShowFolder(raw)
        let bare = TimedRename.cleanMovieName(TimedRename.cleanShow(cleaned))
        let base = bare.isEmpty ? cleaned : bare
        // 注意：这里**故意不再用 TMDB 的名字**。
        // 用户的要求：「tmdb只用海报 名字不用」「文件夹写什么里面就改什么」。
        // 目录名永远以用户自己写的名字为准，TMDB 仅用于拿海报。
        // 去掉名字里的装饰（【】、方括号里的集数、清晰度）
        var s = base
        for p in [#"\s*[\[【][^\]】]*[\]】]\s*"#, #"\s*\([^)]*\)\s*$"#] where s.range(of: p, options: .regularExpression) != nil {
            if s.range(of: p, options: .regularExpression) != nil, p.hasPrefix("\\s*\\(") { continue }
            s = s.replacingOccurrences(of: p, with: " ", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? base : s
    }

    /// 找 TMDB 里对应的那一部（用来起 `剧名 (年份) {tmdb-id}` 这种正式目录名）。
    /// 只在指定类型里搜；名字对得上才返回，对不上返回 nil，不瞎改名。
    func matchTmdb(title: String, kind: String?) async -> TmdbItem? {
        guard TmdbClient.hasAccess else { return nil }
        // 先用纯剧名搜（`龙珠超：比鲁斯`），搜不到再退回原名。
        // 以前直接拿 `龙珠超：比鲁斯 (2026)` 去搜，带年份就搜不到 → 目录名永远拿不到 {tmdb-id}，
        // 这就是「有的剧带 tmdb 标记、有的不带」的原因。
        let bare = TransferService.showPureName(title)
        var items = await TmdbClient.shared.search(bare.isEmpty ? title : bare, kind: kind)
        if items.isEmpty { items = await TmdbClient.shared.search(title, kind: kind) }
        guard !items.isEmpty else { return nil }
        func norm(_ s: String) -> String {
            TimedRename.cleanShow(s)
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "：", with: "")
                .replacingOccurrences(of: ":", with: "")
                .lowercased()
        }
        let want = norm(bare.isEmpty ? title : bare)
        guard !want.isEmpty else { return nil }
        if let exact = items.first(where: { norm($0.name) == want || norm($0.originalName) == want }) { return exact }
        return items.first(where: { let n = norm($0.name); return n.hasPrefix(want) || want.hasPrefix(n) })
    }

    /// 去掉年份，方便按「同一部」比对（`鬼谜东宫 (2026)` → `鬼谜东宫`）。
    static func normalizeForKind(_ t: String) -> String {
        TimedRename.cleanMovieName(TimedRename.cleanShow(t))
    }

    /// 转存完再去磁盘上确认：文件落在 剧集/ 还是 电影/ 下。
    /// 看得到目录结构就是最硬的证据，比名字和 TMDB 都准。
    func confirmFromDisk(id: UUID) async -> Bool? {
        guard let w = watches.first(where: { $0.id == id }), isQuarkConnected else { return nil }
        let user = UserDefaults(suiteName: "com.local.AListHelper")?.integer(forKey: "port") ?? 0
        guard let base = URL(string: "http://127.0.0.1:\(user == 0 ? 5245 : user)/dav/") else { return nil }
        let show = TransferService.normalizeShowFolder(w.title)
        let settings = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        let name = settings.string(forKey: "lastKnownAdminUsername") ?? "admin"
        let pass = settings.string(forKey: "lastKnownAdminPassword") ?? "admin"
        // 两边都有目录时，看谁更「像」：电影目录里应该是裸视频文件，
        // 剧集目录里是视频或季目录。只有一个目录就直接用它。
        var found: [(folder: MediaFolder, movie: Bool, videos: Int, dirs: Int)] = []
        for f in [MediaFolder.movie, MediaFolder.tv] {
            let path = "/kauke/" + f.rawValue + "/" + show
            guard let u = TimedRename.resolveRootURL(path, davBase: base) else { continue }
            guard let list = try? await WebDAV.list(url: u, username: name, password: pass), !list.isEmpty else { continue }
            let videos = list.filter { !$0.isDirectory && AppModel.isVideo($0.name) }.count
            let dirs = list.filter { $0.isDirectory }.count
            found.append((f, f == .movie, videos, dirs))
        }
        guard let pick = found.first else { return nil }
        var best = pick
        if found.count > 1 {
            // 裸视频在电影目录 → 电影；视频/季目录在剧集目录 → 剧集
            let movieScore = found.filter { $0.movie }.reduce(0) { $0 + $1.videos }
            let tvScore = found.filter { !$0.movie }.reduce(0) { $0 + $1.videos + $1.dirs }
            best = movieScore > tvScore ? found.first(where: { $0.movie })! : found.first(where: { !$0.movie })!
        }
        let movie = best.movie
        updateWatch(id: id) { $0.isMovie = movie; $0.folderWasLearned = true; $0.folder = best.folder.rawValue }
        // 缓存一份名字→类型：TMDB 连不上、文件又被挪走时，下次照样按电影处理
        Self.rememberKind(TimedRename.cleanShow(Self.normalizeForKind(w.title)), isMovie: movie)
        Self.rememberKind(w.title, isMovie: movie)
        return movie
    }

    /// 加一部要追的剧。已有的同一部剧直接返回原来那条（保留进度），
    /// 避免每次点「获取」都把看过的集数清零。
    @discardableResult
    func addWatch(_ w: Watch) -> Watch {
        if let exist = watches.first(where: { $0.title == w.title || $0.keyword == w.keyword }) {
            var merged = exist
            if merged.poster.isEmpty { merged.poster = w.poster }
            // 已经确认过是电影/剧集的（或这次按 TMDB 确认的）以确认结果为准；
            // 没确认过的才跟着这次加的走。
            if w.folderWasLearned || !merged.folderWasLearned {
                if w.folderWasLearned {
                    merged.isMovie = w.isMovie
                    merged.folderWasLearned = true
                    merged.folder = w.folder
                } else if !merged.folderWasLearned {
                    merged.folder = w.folder
                    merged.isMovie = w.isMovie
                }
            }
            if let i = watches.firstIndex(where: { $0.id == exist.id }) {
                watches[i] = merged
                persistWatches()
            }
            return merged
        }
        var list = watches
        list.append(w)
        watches = list
        persistWatches()
        return w
    }

    func removeWatch(id: UUID) {
        watches.removeAll { $0.id == id }
        persistWatches()
    }

    /// 按名字找追更项并改它（手动链接日检用：手上只有作品名）。
    func updateWatchByName(_ title: String, mutate: (inout Watch) -> Void) {
        guard let w = watches.first(where: { $0.title == title || $0.keyword == title }) else { return }
        updateWatch(id: w.id, mutate: mutate)
    }

    func updateWatch(id: UUID, mutate: (inout Watch) -> Void) {
        guard let i = watches.firstIndex(where: { $0.id == id }) else { return }
        var w = watches[i]
        mutate(&w)
        watches[i] = w
        persistWatches()
    }

    /// 记一条成功转存：落一条历史记录，并更新追更项的进度。
    func recordTransfer(_ record: ResourceCenter.TransferRecord, watchId: UUID? = nil) {
        var list = history
        list.insert(record, at: 0)
        if list.count > 500 { list = Array(list.prefix(500)) }
        history = list
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Keys.history)
        }
        guard let watchId, let i = watches.firstIndex(where: { $0.id == watchId }) else { return }
        var w = watches[i]
        if let ep = Int(record.episode), ep > (Int(w.lastEpisode) ?? 0) { w.lastEpisode = record.episode }
        if w.maxSeen < (Int(record.episode) ?? 0) { w.maxSeen = Int(record.episode) ?? w.maxSeen }
        if !record.url.isEmpty, !w.seenUrls.contains(record.url) {
            w.seenUrls.append(record.url)
            if w.seenUrls.count > 60 { w.seenUrls = Array(w.seenUrls.suffix(60)) }
        }
        w.checkedAt = Date()
        w.lastError = ""
        watches[i] = w
        persistWatches()
    }

    func addManualShare(title rawTitle: String, url rawURL: String, folder: MediaFolder) -> (ManualShare?, String?) {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return (nil, "先填写你要用的作品名") }
        guard QuarkClient.parseShareURL(url) != nil else { return (nil, "请填写有效的夸克分享链接") }
        if manualShares.contains(where: { $0.folder == folder && $0.url == url }) {
            return (nil, "这个链接已经在\(folder.rawValue)链接列表里")
        }
        let item = ManualShare(title: title, url: url, folder: folder)
        manualShares.insert(item, at: 0)
        persistManualShares()
        // ===== 手动链接一律进追更列表（剧集 + 电影都要）=====
        // 用户的要求：「剧集和电影都要进追更」。
        // 以前只有剧集才建追更项，电影加进去在追更里根本看不到，更别说海报。
        let isMovie = (folder == .movie)
        let watch: Watch
        var createdByManualLink = false
        if let existing = watches.first(where: { $0.title == title || $0.keyword == title }) {
            watch = existing
        } else {
            watch = addWatch(Watch(title: title, keyword: title, folder: folder.rawValue,
                                   seenUrls: [], enabled: true, isMovie: isMovie,
                                   folderWasLearned: true))
            createdByManualLink = true
        }
        updateWatch(id: watch.id) { w in
            w.title = title
            w.keyword = title
            w.folder = folder.rawValue
            w.isMovie = isMovie
            w.folderWasLearned = true
            w.enabled = true
            if createdByManualLink { w.manualLinkOwned = true }
            if !w.seenUrls.contains(url) { w.seenUrls.append(url) }
        }

        // 海报：立刻同步取一次 TMDB（不等后台任务，界面刷新时就已经有了）
        let nowId = item.id
        Task { @MainActor in
            await self.refreshManualPoster(id: nowId)
        }
        Task { @MainActor in
            // 用户填的名字可能带全角括号 / 缺年份，用 TMDB 正式名再补一次
            if let hit = await self.matchTmdb(title: title, kind: isMovie ? "movie" : "tv"),
               !hit.poster.isEmpty {
                self.setManualPoster(id: nowId, poster: hit.poster)
            }
        }
        return (item, nil)
    }

    func updateManualShare(id: UUID, lastImportedAt: Date? = nil, error: String? = nil) {
        guard let index = manualShares.firstIndex(where: { $0.id == id }) else { return }
        manualShares[index].lastImportedAt = lastImportedAt
        manualShares[index].lastError = error ?? ""
        persistManualShares()
    }

    /// 给手动链接补 TMDB 海报（和追更项共用同一套元数据）。
    /// 按作品名去 TMDB 取海报，写进手动链接和对应的追更项。
    /// 用户反馈「手动保存里面和追更里面都没有海报」——以前只在添加时异步取一次，
    /// 失败或名字带全角括号就永远空着。现在可以随时重取。
    /// 启动时给所有缺海报的手动链接补一遍（老的添加过的也要有封面）。
    func backfillManualPosters() async {
        for share in manualShares where share.poster.isEmpty {
            await refreshManualPoster(id: share.id)
        }
    }

    /// 旧数据修复：手动电影链接以前没进追更列表，现在补建。
    func backfillManualWatches() {
        for share in manualShares {
            let isMovie = (share.folder == .movie)
            if let exist = watches.first(where: { $0.title == share.title || $0.keyword == share.title }) {
                updateWatch(id: exist.id) {
                    $0.isMovie = isMovie
                    $0.folder = share.folder.rawValue
                    $0.folderWasLearned = true
                    $0.enabled = true
                    if !$0.seenUrls.contains(share.url) { $0.seenUrls.append(share.url) }
                }
            } else {
                let w = addWatch(Watch(title: share.title, keyword: share.title,
                                       folder: share.folder.rawValue, seenUrls: [share.url],
                                       enabled: true, isMovie: isMovie, folderWasLearned: true))
                _ = w
            }
        }
    }

    func refreshManualPoster(id: UUID) async {
        guard let share = manualShares.first(where: { $0.id == id }) else { return }
        let kind = share.folder == .movie ? "movie" : "tv"
        // 依次尝试：用户写的名字 → 去掉年份/括号的纯名
        let candidates = [share.title,
                          TransferService.showPureName(share.title),
                          TimedRename.cleanShow(TimedRename.cleanMovieName(share.title))]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for name in candidates {
            if let hit = await matchTmdb(title: name, kind: kind), !hit.poster.isEmpty {
                setManualPoster(id: id, poster: hit.poster)
                return
            }
            // 反方向再试：宽泛搜（tv+movie 都搜），取第一条有海报的
            let loose = await TmdbClient.shared.search(name, kind: nil)
            if let hit = loose.first(where: { !$0.poster.isEmpty }) {
                setManualPoster(id: id, poster: hit.poster)
                return
            }
        }
    }

    func setManualPoster(id: UUID, poster: String) {
        guard let i = manualShares.firstIndex(where: { $0.id == id }), !poster.isEmpty else { return }
        manualShares[i].poster = poster
        persistManualShares()
        // 追更列表也要显示同一张海报
        let title = manualShares[i].title
        if let w = watches.first(where: { $0.title == title || $0.keyword == title }) {
            updateWatch(id: w.id) { $0.poster = poster }
        }
    }

    func setManualWatched(id: UUID, from: Int?, to: Int?, enabled: Bool, season: Int? = nil) {
        guard let i = manualShares.firstIndex(where: { $0.id == id }) else { return }
        manualShares[i].watchedFrom = from
        manualShares[i].watchedTo = to
        manualShares[i].watchedEnabled = enabled
        manualShares[i].watchedSeason = season
        if season != nil { manualShares[i].watchedPartsText = "" }   // 剧集不用部号，避免串味
        persistManualShares()
        // 同步到追更项：巡检按同一区间（含季号）跳过
        if let w = watches.first(where: { $0.title == manualShares[i].title || $0.keyword == manualShares[i].title }) {
            updateWatch(id: w.id) {
                $0.watchedFrom = from
                $0.watchedTo = to
                $0.watchedEnabled = enabled
                $0.watchedSeason = season
            }
        }
    }

    /// 只改「已观看」里的**单个字段**。
    ///
    /// 用户的反馈：「勾选已观看，写 1 季、多少集，写完前面的季就消失了」。
    /// 原因是卡片上三个输入框各自把**整组值**写回（用界面渲染时抓到的旧值），
    /// 后写的字段会把刚写好的季号/集号覆盖回旧值 —— 三个框互相打架。
    /// 现在一个字段只改它自己，别的一律不碰。
    private func syncManualWatchedToWatch(_ i: Int) {
        let m = manualShares[i]
        guard let w = watches.first(where: { $0.title == m.title || $0.keyword == m.title }) else { return }
        updateWatch(id: w.id) {
            $0.watchedFrom = m.watchedFrom
            $0.watchedTo = m.watchedTo
            $0.watchedEnabled = m.watchedEnabled
            $0.watchedSeason = m.watchedSeason
            $0.watchedPartsText = m.watchedPartsText
        }
    }

    func setManualWatchedEnabled(id: UUID, enabled: Bool) {
        guard let i = manualShares.firstIndex(where: { $0.id == id }) else { return }
        manualShares[i].watchedEnabled = enabled
        persistManualShares()
        syncManualWatchedToWatch(i)
    }

    func setManualWatchedSeason(id: UUID, season: Int?) {
        guard let i = manualShares.firstIndex(where: { $0.id == id }) else { return }
        manualShares[i].watchedSeason = season
        persistManualShares()
        syncManualWatchedToWatch(i)
    }

    func setManualWatchedFrom(id: UUID, from: Int?) {
        guard let i = manualShares.firstIndex(where: { $0.id == id }) else { return }
        manualShares[i].watchedFrom = from
        persistManualShares()
        syncManualWatchedToWatch(i)
    }

    func setManualWatchedTo(id: UUID, to: Int?) {
        guard let i = manualShares.firstIndex(where: { $0.id == id }) else { return }
        manualShares[i].watchedTo = to
        persistManualShares()
        syncManualWatchedToWatch(i)
    }

    /// 保存方式（卡片的「详 情」里改）：下次更新 / 巡检都按它执行。
    func setManualSaveMode(id: UUID, mode: TransferService.EpisodePick.Mode, text: String) {
        guard let i = manualShares.firstIndex(where: { $0.id == id }) else { return }
        switch mode {
        case .all: manualShares[i].saveModeRaw = "all"
        case .only: manualShares[i].saveModeRaw = "only"
        case .from: manualShares[i].saveModeRaw = "from"
        case .range: manualShares[i].saveModeRaw = "range"
        }
        manualShares[i].saveTextRaw = text
        persistManualShares()
    }

    /// 电影用：记「已观看第几部」（原始文本，例如 `1,2,5`）。
    func setManualWatchedParts(id: UUID, text: String, enabled: Bool) {
        guard let i = manualShares.firstIndex(where: { $0.id == id }) else { return }
        manualShares[i].watchedPartsText = text
        manualShares[i].watchedEnabled = enabled
        let title = manualShares[i].title
        persistManualShares()
        if let w = watches.first(where: { $0.title == title || $0.keyword == title }) {
            updateWatch(id: w.id) {
                $0.watchedPartsText = text
                $0.watchedEnabled = enabled
            }
        }
    }

    func removeManualShare(id: UUID) {
        guard let item = manualShares.first(where: { $0.id == id }) else { return }
        manualShares.removeAll { $0.id == id }
        persistManualShares()

        // 用户删掉手动链接以后，不许再推这部剧。
        // 以前只把链接从「别转存」列表里摘掉，追更项还留着：
        // 定时巡检照样会跑（甚至去资源站换别家搜），照样推「《某某》已是最新」。
        let stillHasManual = manualShares.contains { $0.title == item.title }
        guard let watch = watches.first(where: { $0.title == item.title || $0.keyword == item.title }) else { return }
        if stillHasManual {
            updateWatch(id: watch.id) { $0.seenUrls.removeAll { $0 == item.url } }
            return
        }
        if watch.manualLinkOwned {
            // 这条追更本来就是这条手动链接建出来的：链接没了，它也没必要留着
            removeWatch(id: watch.id)
        } else {
            // 本来就是自己加的追更（搜索/热门里加的）：只摘掉这条链接，追更照旧
            updateWatch(id: watch.id) { $0.seenUrls.removeAll { $0 == item.url } }
        }
    }

    func updateManualShare(id: UUID, title: String, url: String) -> String? {
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let newURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty else { return "作品名不能为空" }
        guard QuarkClient.parseShareURL(newURL) != nil else { return "请填写有效的夸克分享链接" }
        guard let index = manualShares.firstIndex(where: { $0.id == id }) else { return "链接已不存在" }
        let old = manualShares[index]
        manualShares[index].title = newTitle
        manualShares[index].url = newURL
        persistManualShares()
        if old.folder == .tv {
            let watch = watches.first(where: { $0.title == old.title || $0.keyword == old.title })
                ?? addWatch(Watch(title: newTitle, keyword: newTitle, folder: MediaFolder.tv.rawValue,
                                  seenUrls: [], enabled: true))
            updateWatch(id: watch.id) { w in
                w.title = newTitle
                w.keyword = newTitle
                w.seenUrls.removeAll { $0 == old.url }
                if !w.seenUrls.contains(newURL) { w.seenUrls.append(newURL) }
                w.isMovie = false
                w.folder = MediaFolder.tv.rawValue
                w.folderWasLearned = true
            }
        }
        return nil
    }

    private func persistManualShares() {
        if let data = try? JSONEncoder().encode(manualShares) { defaults.set(data, forKey: Keys.manualShares) }
    }

    private func persistWatches() {
        if let data = try? JSONEncoder().encode(watches) {
            defaults.set(data, forKey: Keys.watches)
        }
    }

    private enum Keys {
        static let cookie = "rc.quark.cookie"
        static let uid = "rc.quark.uid"
        static let watches = "rc.watches"
        static let recent = "rc.recentKeywords"
        static let history = "rc.history"
        static let manualShares = "rc.manualShares"
    }
}
