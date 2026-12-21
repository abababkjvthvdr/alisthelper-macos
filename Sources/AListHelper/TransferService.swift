import Foundation
import Combine

/// 把一条搜索结果转存进夸克，并按规范目录结构落位。
///
/// 流程：
///   1. 解析分享链 → pwd_id / passcode
///   2. 在根目录下找到（或创建）分类目录（剧集 / 电影）
///   3. 在分类目录下找到（或创建）剧名目录
///   4. 换 stoken → 列分享详情 → 保存 → 轮询
///   5. 若分享直接把文件铺在目标目录根上，收进剧名目录
enum TransferService {
    /// 选集策略：一季一季往上一集地补。
    enum EpisodePolicy {
        /// 每季都要（默认）：第 289 集来了，先把 1..288 补齐，只补最近 gapWindow 集。
        case all
        /// 只要最新：跳过中间的集，直接拿最新一集（不看过的剧用这个）。
        case latest
    }

    /// 手动选集：只存指定的集（用户点了「选集」才会带上；nil = 按原来的自动策略）。
    ///
    /// 「获取到我的网盘」不再只有「全都要」：想补哪几集就存哪几集，
    /// 比如分享到 289 集、你只缺 200~289，就只把这几十集拉进网盘。
    struct EpisodePick {
        enum Mode: String, CaseIterable {
            /// 什么都不填 = 全都存（和以前一样）
            case all
            /// 只要填的这几集
            case only
            /// 从第 N 集一直到最新
            case from
            /// 只要一个范围
            case range

            /// 界面上那四个按钮的字
            var title: String {
                switch self {
                case .all: return "全都存"
                case .only: return "只存这几集"
                case .from: return "从第几集起"
                case .range: return "某个区间"
                }
            }
        }
        var mode: Mode = .all
        /// 「只存这几集」用的集号（空格 / 逗号 / 集数区间都能写）
        var episodes: Set<Int> = []
        var from: Int = 0
        var lower: Int = 0
        var upper: Int = 0
        /// 第几季（0 = 哪一季都算）。用户要「多少季的多少集到多少集」，
        /// 所以除了集号，还要能只挑某一季：`第2季 5-12集`。
        var season: Int = 0
        /// 用户填的原文（详情页 ↔ 搜索页之间来回带，保证两边显示一致）
        var text: String = ""

        var wantsAll: Bool { mode == .all }

        /// 给人看的一句话：`第 200–289 集`、`第 12、15 集`、`从第 250 集起`
        var summary: String {
            let prefix = season > 0 ? "第 \(season) 季 " : ""
            switch mode {
            case .all: return season > 0 ? "\(prefix)全部" : "全部"
            case .only:
                let list = episodes.sorted()
                guard !list.isEmpty else { return "全部" }
                let shown = list.prefix(8).map(String.init).joined(separator: "、")
                return list.count > 8 ? "\(prefix)第 \(shown)… 等 \(list.count) 集" : "\(prefix)第 \(shown) 集"
            case .from: return "\(prefix)从第 \(from) 集起"
            case .range: return "\(prefix)第 \(lower)–\(upper) 集"
            }
        }

        /// 这一季要不要
        func wantsSeason(_ s: Int) -> Bool {
            season == 0 || s == season
        }

        /// 这一集要不要
        func contains(_ ep: Int) -> Bool {
            switch mode {
            case .all: return true
            case .only: return episodes.contains(ep)
            case .from: return from > 0 && ep >= from
            case .range: return ep >= lower && ep <= upper
            }
        }

        /// 用户这次想存的集号。手动选集时**绝不能被 TMDB 的分季总集数截断**：
        /// 年番（凡人修仙传 205 集、完美世界 289 集）在 TMDB 里常按「第一季 30 集」记，
        /// 用 `1...total` 去筛会把用户选的 205 筛成空集，然后误报「已经有全部 30 集了」。
        func requestedEpisodes(total: Int = 0) -> Set<Int> {
            switch mode {
            case .all: return total > 0 ? Set(1...total) : []
            case .only: return episodes
            case .from: return from > 0 ? Set(from...max(total, from)) : []
            case .range: return upper >= lower ? Set(lower...upper) : []
            }
        }

        /// 按集号筛分享里的文件。
        ///
        /// 只有**文件名里真写了集号**的才参与筛选：
        ///   `269-4K.高码率.mp4` → 269   `完美世界 第12集.mp4` → 12   `完美世界 s01e05.mp4` → 05
        /// 认不出集号的一律剔除（以前是「跟着走」），因为分享里常夹带
        ///   `基德盘搜安卓app.apk`、`汁源分享.jpg`、`1.mp4`（别的剧第一集）
        /// 把这些存进「完美世界」目录，就成了用户看到的「选了 285 集却进来一堆乱七八糟的」。
        @MainActor
        func apply(_ files: [QuarkItem]) -> [QuarkItem] {
            guard !wantsAll else { return files }
            return files.filter { it in
                if it.isDir { return true }
                guard wantsSeason(ShareRules.season(from: it.name)) else { return false }
                guard let ep = Self.episodeFromName(it.name) else { return false }
                return contains(ep)
            }
        }

        /// 从文件名里认集号；认不出（没说第几集）返回 nil。
        ///
        /// 直接调 `AppModel.episodeNumber` 会踩坑：`完美世界 269-4K.高码率.mp4`
        /// 去掉扩展名后第一段是「269-4K」，`^\d{1,4}[.\s]` 规则匹配不到，
        /// 后面又会把 `4K` 读成集号 4 —— 于是「从 285 集起」筛出来的是 269、271、4K 那一堆。
        /// 所以这里先只认明确写法，最后才用「文件名开头/结尾的纯数字」。
        static func episodeFromName(_ name: String) -> Int? {
            let stem = (name as NSString).deletingPathExtension
            // 分辨率/编码不是集号：2160p、1080p、4K、8K、H.265、x264
            func isNoise(_ v: Int) -> Bool { v == 2160 || v == 1080 || v == 720 || v == 480 || v == 4 || v == 8 }
            let patterns: [(String, Bool)] = [
                (#"[Ss]\d{1,2}\s*[Ee](\d{1,4})"#, false),          // s01e05
                (#"(?i)\bEP?\.?\s*0*(\d{1,4})(?!\d|[pP])"#, false), // EP05 / E05
                (#"第\s*0*(\d{1,4})\s*[集话話期]"#, false),         // 第12集
                (#"(?:^|[\s\[【(（_-])0*(\d{1,4})\s*[集话話]"#, false), // 完美世界 12集
                // 「数字 + 繁/简/国/粤/字」字幕标记：`11繁.mp4` = 第 11 集、`繁2.mkv` = 第 2 集。
                // 用户原话：「繁1就是第一集，繁2就是第二集」。数字是集号，繁/简是字幕标记。
                (#"(?:^|[\s\[【(（_-])0*(\d{1,4})\s*[繁简国粤字]"#, false),
                (#"^[繁简国粤字]体?\s*0*(\d{1,4})(?!\d)"#, false),
                (#"^0*(\d{1,4})(?=\s*[-_.\s]|$)"#, true),          // 269-4K / 269.mp4
                (#"[-_\s]0*(\d{1,4})$"#, true),                      // 完美世界-269
            ]
            for (pattern, numericOnly) in patterns {
                guard let re = try? NSRegularExpression(pattern: pattern),
                      let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
                      let r = Range(m.range(at: 1), in: stem),
                      let v = Int(stem[r]), v > 0, v < 3000 else { continue }
                if numericOnly && isNoise(v) { continue }
                return v
            }
            return nil
        }

        /// 界面上填的那些字 → EpisodePick。填得不对返回 nil（提示用户改一下）。
        /// 支持的写法：
        ///   `200-289`   `200~289`   `第200集-第289集`
        ///   `200, 205,210`   `200 205 210`
        ///   `200-`（从 200 集到最新）
        /// 支持的写法（季是可选的，不写就是哪一季都算）：
        ///   `S2:5-12`   第2季　第 5–12 集
        ///   `S2:5 7 9`  第2季　第 5、7、9 集
        ///   `S2:8`      第2季　从第 8 集起
        ///   `5-12`      不分季　第 5–12 集（和以前一样）
        static func parse(mode: Mode, text: String) -> EpisodePick? {
            var p = EpisodePick()
            p.mode = mode
            var body = text
            // 季：`S2:` / `第2季` / `2季` 打头
            if let m = body.range(of: #"^\s*(?:[Ss](\d{1,2})|第\s*(\d{1,2})\s*季|[Ss]eason\s*(\d{1,2}))\s*[:：]?\s*"#,
                                  options: .regularExpression) {
                let raw = String(body[m]).filter(\.isNumber)
                if let n = Int(raw), n > 0, n < 100 { p.season = n }
                body = String(body[m.upperBound...])
            }
            if mode == .all { p.text = text; return p }
            let nums = body.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }.filter { $0 > 0 && $0 < 5000 }
            switch mode {
            case .all:
                break
            case .only:
                guard !nums.isEmpty else { return nil }
                p.episodes = Set(nums)
            case .from:
                guard let first = nums.first else { return nil }
                p.from = first
            case .range:
                guard nums.count >= 2 else { return nil }
                p.lower = min(nums[0], nums[1])
                p.upper = max(nums[0], nums[1])
                guard p.upper - p.lower < 3000 else { return nil }
            }
            p.text = text
            return p
        }
    }

    /// 补齐窗口：默认只补最近 30 集，避免一部 300 集的国漫一次性把网盘塞满。
    static var gapWindow: Int { 30 }
    /// 转存结果
    /// 内核那边一次搜索「全部资源站都跑完了」。
    ///
    /// 搜索页靠它决定什么时候弹海报详情：以前是结果文件一写出来（可能只有一条）
    /// 就开始识别、弹卡片，用户看到的标题条数一直在变。现在等搜完再弹，
    /// 卡片上的「选哪个版本」也是搜完之后的状态。
    static let searchFinished = CurrentValueSubject<String, Never>("")
    /// 搜索还没结束（内核还在扫资源站）。
    ///
    /// 搜索页等这个变成 false 再识别海报：以前结果文件只写了一条就开始认，
    /// 认出来的是「没资源」的那种空卡，搜完才补上。
    static let searchRunning = CurrentValueSubject<Bool, Never>(false)

    /// 资源中心自己的「压缩包」开关（和 Infuse 改名工具分开设置）。
    /// 默认**跳过**：用户原话「zip 不管」「zip 不下载」——
    /// 以前资源中心把 `12-4K.高码率.mp4.zip` 当普通文件存进网盘，
    /// 一个文件夹里塞几十个 1GB 的 zip，看着就是一堆没改名的垃圾。
    static var skipArchivesInResourceCenter: Bool {
        get {
            let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
            if d.object(forKey: "rc.skip.archives") == nil { return true }
            return d.bool(forKey: "rc.skip.archives")
        }
        set { (UserDefaults(suiteName: "com.local.AListHelper") ?? .standard).set(newValue, forKey: "rc.skip.archives") }
    }

    /// 压缩包：`.zip` / `.rar` / `.7z` / `.tar` / `.gz`
    static func isArchive(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["zip", "rar", "7z", "tar", "gz", "tar.gz", "bz2", "xz"].contains(ext)
    }

    /// 给 SwiftUI 用的两种信号（`.onReceive` 要 `Publisher`，不能用 `$` 前缀取类里的 subject）
    static var searchFinishedSignal: AnyPublisher<String, Never> { searchFinished.eraseToAnyPublisher() }
    static var searchRunningSignal: AnyPublisher<Bool, Never> { searchRunning.eraseToAnyPublisher() }

    /// 开始搜一个关键词
    @MainActor
    static func beginSearch(_ keyword: String) {
        _ = keyword
        searchRunning.send(true)
    }

    /// 搜完了（内核把结果文件清掉了）
    @MainActor
    static func finishSearch(_ keyword: String) {
        searchRunning.send(false)
        searchFinished.send(keyword)
    }

    struct Outcome {
        var ok: Bool
        var message: String
        /// 落位后的目录 fid
        var targetFid: String = ""
        /// 这次实际用的是哪条分享
        var usedURL: String = ""
        /// 中途换过几条（链接失效自动换别的）
        var switched: Int = 0
        /// 这次真正新增的集号（排序好），用来写推送文案
        var addedEpisodes: [Int] = []
        /// 转完之后目录里全部的集号
        var allEpisodes: [Int] = []
        /// 这次新增的「季 + 集」。第一季第 1 集和第二季第 1 集是两回事，
        /// 所以推送和去重都按这个走（addedEpisodes 只留集号给老地方用）。
        var addedKeys: [EpKey] = []
        /// 转完之后目录里全部的「季 + 集」
        var allKeys: [EpKey] = []
        /// 这次新增的字节数（用来写「约 2.9 GB」）
        var addedBytes: Int64 = 0
        /// 这次新落盘的原始文件名（整理前的名字）。推送里要逐条写清「这次新增了哪些文件」。
        var addedFiles: [String] = []
        /// 整理后的正式目录名（`完美世界 (2021) {tmdb-124003}`）
        var organizedAs: String = ""
        /// 改名是不是**真的做完了**。推送要等这里为 true 才发（用户：全完事了再推送）
        var renamed: Bool = false
    }

    /// 把一条分享按「这部剧」过滤后要保存的条目。
    /// 分享里夹带别的剧时，这里会把无关文件剔掉。
    struct SharePlan {
        var items: [QuarkItem] = []
        var total: Int = 0          // 分享里一共多少文件
        var kept: Int = 0           // 属于这部剧的有多少
        var maxEpisode: Int = 0     // 这部剧在这条分享里的最大集号
        var compatible: Bool = true // 集数是否和 TMDB 对得上
    }

    /// 一次「获取」：按排序依次试每条夸克分享，直到真的转进新内容。
    ///
    /// 用户的原话是「点转存那个分享链接不会更新了，你就要去自动转存别的分享链接」，
    /// 所以这里不是挑一条就完事，而是：
    ///   1. 按打分排好序，从第一条开始试
    ///   2. 单条最多试 maxAttempts 条
    ///   3. 某条失败（链接失效/分享为空/没转进新文件）就记下来，接着试下一条
    ///   4. 成功后把「哪些链接试过、哪个是这次用的」记进追更项，下次巡检不会再卡死同一条
    @MainActor
    static func acquire(candidates: [ResourceSearch.Result],
                        title: String,
                        folder: ResourceCenter.MediaFolder,
                        watchId: UUID? = nil,
                        policy: EpisodePolicy = .all,
                        center centerParam: ResourceCenter? = nil,
                        maxAttempts: Int = 4,
                        skipRange: ClosedRange<Int>? = nil,
                        skipText: String = "",
                        pick: EpisodePick? = nil) async -> Outcome {
        let center = centerParam ?? .shared
        guard center.isQuarkConnected else {
            return Outcome(ok: false, message: "还没连接夸克网盘，先在设置里扫码登录")
        }
        let showName = normalizeShowFolder(title)
        let client = QuarkClient(cookie: center.quarkCookie)
        // 分类按 TMDB 重新确认一次：调用方传错（电影叫进「剧集」、或反过来），进来就纠正，
        // 不靠界面上那个开关。用户的原则只有一句：「剧集放剧集里，电影放电影里」。
        let folder = await verifiedFolder(folder, title: title)

        // ===== 外层标题声明的集数上限（用户规则：外面写几集就只收几集）=====
        // 取所有候选里「更 N 集」的最大值：多条分享（更8集 / 更11集）时要能收全 11 集。
        // 合集包不算（isMegaPack 里混着好几部剧的集数，取 max 会把上限拉到几百）。
        // 例：黑色五叶草第二季 → 11；TMDB 没匹配到（total=0）时这条尤其重要。
        let outerLimit = candidates.compactMap { r -> Int? in
            guard !r.isMegaPack else { return nil }
            let n = maxEpisode(in: r.title)
            return n > 0 ? n : nil
        }.max() ?? 0
        DistLog.write("outer-limit 《\(showName)》=\(outerLimit)")
        var removedTotal = 0

        // 本地已有的集号：决定「补哪些集」
        var have: Set<Int> = []
        // 网盘里已存的「季+集」，作为本次转存的增量基线：只补比它更新的集，缺的中间集不补。
        var savedKeys: Set<EpKey> = []
        var madeRootFolder = false
        do {
            let rootId = center.rootFid.isEmpty ? "0" : center.rootFid
            let categoryId = try await folderId(folder.rawValue, parentId: rootId, client: client).id
            // 同一部剧只能有一个文件夹：先找已经存在的那个（`完美世界`、`完美世界 (2021) {tmdb-124003}`
            // 都算同一部），有就并进去；都没有才新建。
            let made = try await showFolderId(showName, categoryId: categoryId, client: client)
            let showId = made.id
            madeRootFolder = made.created
            let items = (try? await client.listItems(directoryId: showId, size: 200)) ?? []
            for it in items { have.formUnion(episodes(in: it.name)) }
            savedKeys = await existingEpisodes(client: client, directoryId: showId, season: 0)
        } catch let e as QuarkAuthError {
            DistLog.write("acquire-exit 《\(showName)》 夸克登录失效：\(e.message)")
            return Outcome(ok: false, message: e.message)
        } catch {
            // 目录列不出来不影响转存，继续
        }

        // ===== 先把「已经存进去的旧目录」按外层集数收拾干净 =====
        // 用户的痛点：外面写 11 集，之前误存了一堆剧场版/第一季/全系列编号，目录里躺了 600 个文件。
        // 这些不是这次转存能覆盖的（都在目录里了），所以进来先清一遍，不等转存成功。
        // 只在「外层明确写了集数」(outerLimit>0) 时动手，避免误伤没集数的作品；失败也不影响后续转存。
        if outerLimit > 0, folder != .movie {
            let rootId = center.rootFid.isEmpty ? "0" : center.rootFid
            if let cat = try? await folderId(folder.rawValue, parentId: rootId, client: client).id,
               let fid = try? await showFolderId(showName, categoryId: cat, client: client).id {
                let outcome = Outcome(ok: true, message: "", targetFid: fid)
                let pruned = await tidyAfterTransfer(outcome, folder: folder, showName: showName,
                                                     client: client, before: have, pick: pick,
                                                     outerLimit: outerLimit)
                if pruned.removed > 0 {
                    removedTotal += pruned.removed
                    DistLog.write("pre-prune 《\(showName)》 清理旧目录 \(pruned.removed) 个超号/无集号/重复文件（外层上限 \(outerLimit)）")
                }
            }
        }

        // 被夸克封禁（违规内容）的链接：**一个都不再试**。
        // 用户的要求：「遇到违规先把那条链接拉黑，自动换别的」。
        // 仙逆那 34 条链接全撞 41010，以前每次巡检都白跑一圈、永远失败。
        let dead = Set(center.watches.first(where: { $0.id == watchId })?.deadUrls ?? [])
        let liveCandidates = dead.isEmpty ? candidates : candidates.filter { !dead.contains($0.url) }
        if liveCandidates.isEmpty, !candidates.isEmpty {
            DistLog.write("acquire-exit 《\(showName)》 候选链接全部已被拉黑 cand=\(candidates.count) dead=\(dead.count)")
            return Outcome(ok: false,
                           message: "这些分享都被夸克判为违规封禁了（\(dead.count) 条），已全部拉黑，换个关键词再搜")
        }
        // 同一条分享常被多个 TG 频道重复转发，按 URL 去重；
        // 外层标题明显就不是视频剧集（有声书/小说/PS 教程）的直接跳过，省掉几百次无效分享请求。
        let nonVideoHints = ["有声书", "有声剧", "mp3", ".txt", "epub", "mobi", "精校版",
                             "全本", "小说", "ps教程", "修图", "设计课程", "团练",
                             "妆效", "调色", "角色班", "立体字"]
        var seenURLs = Set<String>()
        let candidates = liveCandidates.filter { r in
            guard seenURLs.insert(r.url).inserted else { return false }
            let low = r.title.lowercased()
            return !nonVideoHints.contains { low.contains($0) }
        }
        DistLog.write("candidate-filter 《\(showName)》 \(liveCandidates.count) -> \(candidates.count)（去重+非视频预筛）")

        // ===== 巡检快速判定：全站分享都不比网盘已存的最大集更新 → 立刻收工 =====
        // 以前没有这一道，明明网盘已经有 194 集、全站最高也只有 194 集，
        // 却还要逐条打开几百条分享去确认，巡检跑十几分钟都停不下来。
        let isWatchSweep = (watchId != nil && pick == nil)
        if isWatchSweep, folder != .movie {
            let savedMax = savedKeys.max()?.episode ?? 0
            // 标题没写集数的分享（多为 TG 转发）实测最多 8 条，避免漏掉「标题没写但实际更新」的链接
            let untitled = Array(candidates.filter { maxEpisode(in: $0.title) == 0 }.prefix(8))
            var probedMax = 0
            for r in untitled {
                if let ep = await probeMaxEpisode(url: r.url, client: client) {
                    probedMax = max(probedMax, ep)
                }
            }
            let bestClaimed = max(outerLimit, probedMax)
            if savedMax > 0, bestClaimed > 0, savedMax >= bestClaimed {
                DistLog.write("watch-early-stop 《\(showName)》 网盘已到 \(savedMax) 集，全站候选最高 \(bestClaimed) 集（实测 \(probedMax)），无新集直接收工")
                var res = Outcome(ok: true, message: "《\(title)》网盘已存到第 \(savedMax) 集，全站分享最高到第 \(bestClaimed) 集，暂无新集")
                res.allEpisodes = savedKeys.map(\.episode).sorted()
                return res
            }
            DistLog.write("watch-probe 《\(showName)》 网盘已到 \(savedMax) 集，全站候选最高 \(bestClaimed) 集（实测 \(probedMax)），继续找新集")
        }

        var already = Set(center.history.filter { $0.title == showName }.map(\.url))
        // 上次用过的链接如果这次还是那条，先让它去队尾——它要是不更新了，
        // 后面的新链接会立刻补上，不会卡在「这条没更新」上面反复空转。
        if let last = ResourceCenter.lastShareURL(for: title) {
            center.previouslyUsedURLs.insert(last)
        }
        // 巡检时带上「以前用过但没带来新集」的链接：它们的分享可能已经不再更新，
        // 排序会把它们排到最后，优先试资源站上新发的分享。
        already.formUnion(center.previouslyUsedURLs)

        // 手动选集：先把「哪几条分享里真有这几集」挑出来，一集都没有的不用试。
        // 探测失败（链接失效、分享被取消、限流）不算数，退回正常排队，由转存那一步再筛。
        var usable: [ResourceSearch.Result]?
        var probeReport: [String: Set<Int>] = [:]
        if let pick, !pick.wantsAll, candidates.contains(where: \.isQuark) {
            let probed = await sharesContaining(pick, queue: candidates.filter(\.isQuark),
                                                client: client, show: showName, report: &probeReport)
            usable = probed
            if probed.isEmpty {
                // 一条都没有你要的集 → **一集都不存**，把「每条分享里有哪几集」说清楚
                let found = probeReport.values.flatMap { $0 }.sorted()
                let seen = found.isEmpty
                    ? "（这些分享读不到内容，链接可能已失效）"
                    : "（它们里面有第 \(found.prefix(20).map(String.init).joined(separator: "、")) 集）"
                // 长剧（遮天 208 集这种）：用户按「第 72 集」选，但分享按「年番2 第12集」标，
                // 直说清楚，不然只会看到「一集都没存」。
                var hint = ""
                if pick.season == 0, let top = found.max(), top <= 60 {
                    hint = "。资源站里这类长剧常按「年番 / 季」分开发（每条分享只有几十集），在「季」里选第几番再试一次"
                }
                DistLog.write("acquire-exit 《\(showName)》 选集探测无命中 pick=\(pick.summary) probed=\(probeReport.count) found=\(found.prefix(30).map(String.init).joined(separator: ","))")
                return Outcome(ok: false,
                               message: "没找到有 \(pick.summary) 的分享，一集都没存\(seen)\(hint)")
            }
        }

        var queue: [ResourceSearch.Result]
        if let usable {
            guard !usable.isEmpty else {
                DistLog.write("acquire-exit 《\(showName)》 usable 为空")
                return Outcome(ok: false, message: "这几条分享里都没有你选的集（\(pick?.summary ?? "")），换一条分享或者改选集试试")
            }
            queue = usable.count == 1
                ? Array(usable.prefix(1))
                : await ranked(candidates: usable, title: title, haveEpisodes: have,
                               alreadySaved: already, policy: policy, pick: pick)
            if queue.isEmpty { queue = usable }
        } else if candidates.count == 1, let only = candidates.first, only.isQuark {
            queue = [only]
        } else {
            queue = await ranked(candidates: candidates,
                                 title: title,
                                 haveEpisodes: have,
                                 alreadySaved: already,
                                 policy: policy,
                                 pick: pick)
        }
        guard !queue.isEmpty else {
            DistLog.write("acquire-exit 《\(showName)》 queue 为空 cand=\(candidates.count)")
            return Outcome(ok: false, message: "没有可转存的夸克资源（换个关键词，或资源站里还没有这部剧）")
        }

        // ===== Rule 7（来自 mediary-scout 的真实教训）：标题明说没覆盖，就别转 =====
        //
        // 他们的原话：
        //   Resource: "第二季 更新至03集"  /  缺 S02E04
        //   → Clearly does NOT include E04 → SKIP immediately, do NOT transfer "just in case"
        // 要拒绝的「不死心」借口：先转存在说 / 碰运气万一有隐藏集 / 虽然写 03 但可能有 04
        //
        // 我们以前没有这道检查：你缺第 4 集，标题写着「更新至03集」，照样去转存，
        // 转完发现没有，白占额度、白花时间。现在直接跳过。
        if let need = neededEpisodes(have: have, pick: pick, total: await expectedEpisodes(title: title)) {
            let before = queue.count
            queue = queue.filter { r in
                let claimed = maxEpisode(in: r.title)
                // 标题没写集号（claimed == 0）就不拦，那种分享可能只是没标
                if claimed == 0 { return true }
                // 标题写的最大集号能不能覆盖「我要的最小那一集」
                return claimed >= (need.min() ?? 0)
            }
            if queue.count != before {
                DistLog.write("Rule7: 《\(title)》跳过 \(before - queue.count) 条标题不覆盖的分享（需要第 \(need.min() ?? 0) 集起）")
            }
            if queue.isEmpty {
                DistLog.write("acquire-exit 《\(showName)》 Rule7 全部过滤 need=\(need.min() ?? 0)")
                return Outcome(ok: false,
                               message: "这些分享的标题都写着更新到更早的集数，覆盖不到你要的集（需要第 \(need.min() ?? 0) 集），已跳过，没有白转存")
            }
        }

        // 队列第一条 = 集数最多、最全的那条分享；先试它，真的带不来新集再换下一条。
        var lastMessage = ""
        let missingSelection = ""
        var tried = 0
        /// 选了集但试过的分享里都没有这几集（最后用来给准确提示）
        // ===== 多链接合并补全 =====
        // 一部剧的集常分散在好几条分享里（A 有 1-10，B 有 11-20…）。
        // 所以不再「第一条成功就收工」，而是一条条补：缺哪几集就找哪几条分享，
        // 全都收进同一个 `剧集/剧名 (年份) {tmdb-id}/`，最后统一改名。
        // 选了「第 N 季」时，总集数要按那一季算（一季 12 集，全剧 50 集 →
        // 用 50 当上限，第 2 季的 1-12 集会被当成「还没齐」，一直往下试别的分享）
        let allTotal = await tmdbTotalEpisodes(title: title)
        var total = allTotal
        if let pick, pick.season > 0, let s = await tmdbSeasonEpisodes(title: title, season: pick.season), s > 0 {
            total = s
        }
        DistLog.write("total 《\(showName)》=\(total)")
        var addedAll: Set<Int> = []
        var addedFilesAll: [String] = []
        var usedURLs: [String] = []
        var lastURL = ""
        var round = 0
        /// 连续遇到空分享仅用于记录；不能拿它作为停止条件。
        /// 用户提供的资源站失效率接近 90%，连续几个空/失效链接后面仍可能有活链。
        var emptyRuns = 0
        /// 连续「转存成功但没带来任何变化」的分享数。
        /// 和 emptyRuns（失效/空分享）分开：失效链接要继续试（用户要求全站搜），
        /// 但「成功了却没新集、也没有更大版本替换」说明网盘里已经有这部剧了，
        /// 再试几十条只会白等 10 分钟。攒够就停并明确告诉用户。
        var noGainRuns = 0
        var stoppedAsAlreadyHave = false
        // 上一轮收拾完目录里的集号集合。早停只看「目录集号是否真的变多」，
        // 绝不能用 clean.added / clean.removed——去重会反复删掉重复文件让 removed>0、
        // 又因 before 快照对不上让 added>0，两个信号都在抖动，会让早停永不触发、死循环转存。
        var lastEpisodeSet: Set<Int> = []
        // ===== 全量候选尝试 =====
        //
        // 用户的要求：「全搜索站搜索，不是几个失效的就停了」。
        // 以前有三道过早停止：最多 40 条、连续 6 个空分享、前 8 条没新增。
        // 对失效率 90% 的资源站，这等于只扫了前面一小段死链，后面的活链没有机会。
        // 现在按排序后的完整队列一直尝试；仅在已经补齐目标集数或电影成功后停止。
        let isMovie = folder == .movie
        for item in queue {
            if isMovie, !addedAll.isEmpty { break }
            // 巡检兜底上限：避免极端情况下试完几百条失效/无关链接、跑十几分钟不结束
            if watchId != nil, pick == nil, tried >= 60 {
                DistLog.write("watch-attempt-limit 《\(showName)》 已试 \(tried) 条分享，停止本轮巡检")
                break
            }
            // 巡检增量快筛：标题明写「更新至 N 集」且 N <= 网盘已存最大集，
            // 这条分享不可能带来新集，直接跳过，不打开分享、不消耗尝试次数。
            if watchId != nil, pick == nil, folder != .movie {
                let claimed = maxEpisode(in: item.title)
                let savedMax = savedKeys.max()?.episode ?? 0
                if claimed > 0, savedMax > 0, claimed <= savedMax { continue }
            }
            // 还缺哪些集：手动选集时按用户选的集号算，不受 TMDB 分季总集数 total 截断
            let stillMissing: Set<Int> = {
                if let pick, !pick.wantsAll {
                    return pick.requestedEpisodes(total: total).subtracting(have).subtracting(addedAll)
                }
                guard total > 0 else { return [] }
                return Set(1...total).subtracting(have).subtracting(addedAll)
            }()
            if total > 0 && stillMissing.isEmpty && !addedAll.isEmpty { break }
            round += 1
            tried += 1
            // 「只补比网盘已存最大集更新的集」是巡检/全自动规则；用户明确手动选集时
            // 以选集为准（比如想补回前面缺的旧集），不套增量基线。
            let baseline = (pick?.wantsAll == false) ? nil : savedKeys.max()
            let outcome = await transfer(item, folder: folder, showTitle: title, center: center,
                                         skipRange: skipRange, skipText: skipText, pick: pick,
                                         outerLimit: outerLimit, onlyNewerThan: baseline)
            guard outcome.ok else {
                lastMessage = outcome.message
                // 写入外壳日志：界面「一直转存」时，打开 /tmp/alisthelper-wrapper.log
                // 就能看到每条分享到底因为什么被跳过，不再只能靠猜。
                DistLog.write("transfer-fail 《\(showName)》 #\(tried) \(item.title.prefix(72)) -> \(outcome.message)")
                // 容量/权益超限是账号级问题：换多少条分享都一样，继续试只会刷接口。
                if outcome.message.contains("容量/权益超限") { break }
                // 「这条分享是空的 / 没视频」不算踩坑：全站搜刮时会连试几十条，
                // 不能因为前面几条空分享就把它们全记成「已用过」。
                if !outcome.message.contains("是空的") {
                    emptyRuns = 0
                    if let watchId {
                        center.updateWatch(id: watchId) { w in
                            if !w.seenUrls.contains(item.url) { w.seenUrls.append(item.url) }
                            // 被夸克封禁的链接拉黑，以后直接跳过（不再浪费轮次）
                            if outcome.message.contains("作废") || outcome.message.contains("违规"),
                               !w.deadUrls.contains(item.url) {
                                w.deadUrls.append(item.url)
                                DistLog.write("《\(showName)》拉黑违规链接：\(item.url)")
                            }
                            w.lastError = outcome.message
                        }
                    }
                } else {
                    emptyRuns += 1
                    // 只记录连续空分享，不提前停止；后面的资源源仍可能有可用链接。
                    DistLog.write("《\(showName)》连续空/无视频分享 \(emptyRuns) 条，继续尝试后续链接")
                }
                continue
            }
            emptyRuns = 0
            let clean = await tidyAfterTransfer(outcome, folder: folder, showName: showName,
                                                client: client, before: have.union(addedAll), pick: pick,
                                                outerLimit: outerLimit)
            // 巡检增量基线随落盘前移：下一条分享不会再把刚存好的同一集重复转存一遍
            if watchId != nil, pick == nil {
                savedKeys.formUnion(outcome.allKeys)
                savedKeys.formUnion(clean.allEpisodes.map { EpKey(season: 1, episode: $0) })
            }
            _ = await tidyNested(outcome, folder: folder, showName: showName, client: client,
                                 pick: pick, madeRootFolder: madeRootFolder)
            if !clean.added.isEmpty {
                addedAll.formUnion(clean.added)
                addedFilesAll += outcome.addedFiles
                usedURLs.append(item.url)
                lastURL = item.url
                removedTotal += clean.removed
                ResourceCenter.rememberShareURL(item.url, for: title)
            }
            // 「成功但没带来任何变化」计数：只看目录里的集号集合有没有真的变多。
            // 绝不能用 clean.added/clean.removed：去重会反复删重复文件让 removed>0、
            // 又因转存前快照对不上让 added>0，两个信号都在抖动 → 早停永不触发、死循环。
            // 稳定的信号是「收拾完目录里现在有哪些集号」(clean.allEpisodes)。
            let currentEpisodes = Set(clean.allEpisodes)
            let gained = currentEpisodes.count > lastEpisodeSet.count
            if gained {
                lastEpisodeSet = currentEpisodes
                noGainRuns = 0
            } else {
                noGainRuns += 1
            }
            // 收工条件一：外层写了「更 N 集」，目录集号已经把 1…N 全覆盖 → 齐了，不用再试。
            // （这是最稳的停止信号，不依赖抖动的 added/removed。）
            if outerLimit > 0, folder != .movie,
               Set(1...outerLimit).isSubset(of: currentEpisodes) {
                DistLog.write("early-stop 《\(showName)》 目录已覆盖 1…\(outerLimit) 全部集号，收工")
                stoppedAsAlreadyHave = true
                break
            }
            // 收工条件二：TMDB 没匹配到（total=0）又没有外层集数时，连续 8 条
            // 「目录集号没变多」就停——网盘里应已有这部剧，后面的分享大概率也是同样的集。
            if total == 0, outerLimit == 0, noGainRuns >= 8 {
                DistLog.write("early-stop 《\(showName)》 连续 \(noGainRuns) 条分享目录集号无增长，网盘里应已有这部剧，停止")
                stoppedAsAlreadyHave = true
                break
            }
            // 知道总集数时：还缺 → 继续下一条分享；补齐了 → 收工
            if total > 0, !stillMissing.isEmpty {
                // 仍有缺集：继续尝试后续所有候选。失效链接多时，不能用前几条的失败推断后面也失败。
                continue
            }
            // total=0 且外层也没写集数：目录集号真的变多了才收工（用稳定信号，避免抖动提前 break 漏集）
            if total == 0, outerLimit == 0, gained { break }
        }

        // 全部合并完，统一整理一次（目录名 + 文件名），保证是同一个文件夹、同一套命名
        let organized = await organizeAfterTransfer(folder: folder, name: showName, title: title)
        let orgn = organized.name

        if !addedAll.isEmpty {
            if let watchId {
                let rec = ResourceCenter.TransferRecord(
                    title: showName,
                    episode: String(addedAll.max() ?? 0),
                    folder: folder.rawValue,
                    url: lastURL,
                    quality: "",
                    at: Date(),
                    automatic: true
                )
                center.recordTransfer(rec, watchId: watchId)
            }
            let partName = (pick?.season ?? 0) >= 2 ? String(format: "/s%02d", pick!.season) : ""
            var msg = "已收进 \(folder.rawValue)/\(orgn.isEmpty ? showName : orgn)\(partName)"
            // 只有真的改好了才敢说「已改名」（以前无条件加，改名失败也这么说）
            if organized.renamed { msg += "，文件已改名" }
            else { msg += "，但改名没完成（下次巡检会再试）" }
            let eps = addedAll.sorted()
            if folder == .movie {
                msg += "；新增 \(eps.count) 个文件"
            } else {
                msg += "；新增 \(eps.count) 集：第 \(eps.prefix(15).map(String.init).joined(separator: "、"))\(eps.count > 15 ? "…" : "") 集"
            }
            if usedURLs.count > 1 { msg += "（来自 \(usedURLs.count) 条不同分享）" }
            // 手动选集时不再拿 TMDB 分季总集数去评价「还差几集」，避免 205 集存完却说「还差 30 集」
            if total > 0, pick?.wantsAll != false {
                let nowHave = have.union(addedAll)
                let missing = (1...total).filter { !nowHave.contains($0) }
                if missing.isEmpty {
                    msg += "；TMDB 记录 \(total) 集，现在已齐"
                } else {
                    msg += "；TMDB 记录 \(total) 集，还差 \(missing.count) 集（第 \(missing.prefix(12).map(String.init).joined(separator: "、"))\(missing.count > 12 ? "…" : "") 集），可以再点一次从别的分享补"
                }
            }
            if removedTotal > 0 { msg += "；清掉 \(removedTotal) 个重复/无关文件" }
            // 结构：第一部直接放在剧名目录，第二部起才有 s02/s03 子目录
            msg += "（结构：第一部在剧名目录，第 2 部起才建 s02/s03）"
            var res = Outcome(ok: true, message: msg)
            res.addedEpisodes = eps
            res.addedFiles = addedFilesAll
            res.usedURL = lastURL
            res.switched = max(0, usedURLs.count - 1)
            res.organizedAs = orgn
            res.renamed = organized.renamed
            res.targetFid = ""
            res.allEpisodes = have.union(addedAll).sorted()
            return res
        }

        // 一集都没新增：是不是本来就已经齐了？
        // 手动选集时按用户选的集号判断；以前拿 `Set(1...total).filter{pick.contains}`，
        // 年番用户选第 205 集而 TMDB 只记 30 集时 want 为空 → 误报「已经有全部 30 集」。
        if total > 0 || (pick?.wantsAll == false) {
            let want = (pick?.wantsAll == false)
                ? pick!.requestedEpisodes(total: total)
                : (total > 0 ? Set(1...total) : [])
            if !want.isEmpty, want.subtracting(have).isEmpty {
                _ = orgn
                let pickedText = want.sorted().prefix(12).map(String.init).joined(separator: "、")
                let msg = (pick?.wantsAll == false)
                    ? "《\(title)》你选的第 \(pickedText) 集网盘里已经存过了，没有重复保存"
                    : "《\(title)》已经有全部 \(total) 集了，没有重复保存"
                var res = Outcome(ok: true, message: msg)
                res.allEpisodes = have.sorted()
                res.organizedAs = orgn
                res.renamed = organized.renamed
                return res
            }
        }

        if !missingSelection.isEmpty {
            return Outcome(ok: false,
                           message: "试了 \(tried) 条分享，里面都没有 \(missingSelection)（这些分享只到别的集号）。换个关键词再搜，或者在「季」里选「第 2 番（年番）」这种资源站实际的番号")
        }
        // 连续多条「成功但毫无变化」——网盘里已经有这部剧了，明确告诉用户，别再让他等十分钟。
        if stoppedAsAlreadyHave {
            var res = Outcome(ok: true,
                              message: "《\(showName)》网盘里已经有这些集了（试过 \(tried) 条分享，都没有新集、也没有更大的版本可替换），已停止，没有重复保存")
            res.allEpisodes = have.sorted()
            res.organizedAs = showName
            return res
        }
        // 一条都没成功：把「哪几条为什么不行」说清楚，用户在界面上能直接看明白
        let tail = tried > 1 ? "（已自动试过 \(tried) 条分享，都不可用：分享失效/被取消/没有新集）" : ""
        let finalMessage = (lastMessage.isEmpty ? "这些分享都转存失败" : lastMessage) + tail
        DistLog.write("acquire-done 《\(showName)》 tried=\(tried) added=\(addedAll.count) msg=\(finalMessage)")
        return Outcome(ok: false, message: finalMessage)
    }

    /// 转存后立刻整理这一部（目录名 + 文件名），返回给用户看的一行结果。
    ///
    /// 用户的原话：「我之前让你保存完就紧接着改名，你名字也没改」。
    /// 以前只有「追踪」那一支会整理，手动点「获取到我的网盘」只存不改名；
    /// 现在两条路都走这里，存完马上就是 `剧集/完美世界 (2021) {tmdb-124003}/完美世界 s01e287-4K.mp4`。
    @MainActor
    /// 「这次到底需要哪几集」——给 Rule 7 用。
    ///
    /// - 选了具体集（pick）：就是要那几集
    /// - 没选集：需要「本地没有的集」，从 `have` 的最大集之后开始
    /// - 总集数已知：只在 1...total 里算
    /// 返回 nil 表示「说不好需要哪几集」，调用方就不做这道拦截（宁可不拦，也别误拦）。
    static func neededEpisodes(have: Set<Int>, pick: EpisodePick?, total: Int) -> Set<Int>? {
        if let pick, !pick.wantsAll {
            // 手动选的集号优先于 TMDB 分季总集数，不能用 `1...total` 截断
            let want = pick.requestedEpisodes(total: total)
            return want.isEmpty ? nil : want
        }
        // 没选集：本地已有的集不算「需要」
        if have.isEmpty {
            // 本地一集都没有 → 任何一集都算需要，不做拦截
            return nil
        }
        guard total > 0 else { return nil }
        let missing = (1...total).filter { !have.contains($0) }
        return missing.isEmpty ? nil : Set(missing)
    }

    /// 从剧名里抠年份：`嫁金钗 (2026) {tmdb-123}` → `2026`。没有就空字符串。
    /// 语义判定要靠它挡掉同名不同年的作品（《小小的我》2024 vs 2026）。
    static func tmdbYearHint(from name: String) -> String {
        guard let re = try? NSRegularExpression(pattern: #"\b(19|20)\d{2}\b"#) else { return "" }
        let t = name
        guard let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let r = Range(m.range(at: 0), in: t) else { return "" }
        return String(t[r])
    }

    /// 转存后整理这一部（目录名 + 文件名）。
    ///
    /// 返回 (正式目录名, 是否**确实**改好了, 过程摘要)。
    ///
    /// 用户的要求：「全部改完名才算完事，全完事了再推送」。
    /// 以前这里不管改动有没有成功都返回同一个名字，界面就拿不到「改没改成」——
    /// 结果转存一结束就推送「已存进网盘」，而目录里可能还是一堆原盘名。
    /// 现在把「真的改好了没」明确返回出去，推送前据此判断。
    @MainActor
    static func organizeAfterTransfer(folder: ResourceCenter.MediaFolder,
                                      name: String,
                                      title: String) async -> (name: String, renamed: Bool, note: String) {
        // 统一的「转存完紧接着改名」开关：搜索页 / 推荐页 / 手动链接 / 巡检 全走这里，
        // 一处判断全部生效（用户要求行为统一）。
        let renameEnabled = (UserDefaults(suiteName: "com.local.AListHelper") ?? .standard)
            .object(forKey: "rc.watch.renameTogether") as? Bool ?? true
        if !renameEnabled {
            let plain = normalizeShowFolder(name)
            DistLog.write("改名开关关闭：\(plain) 只转存，不改名（交给定时改名）")
            return (plain, false, "只转存，已关闭「转存完紧接着改名」")
        }

        let settings = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        let user = settings.string(forKey: "lastKnownAdminUsername") ?? "admin"
        let pass = settings.string(forKey: "lastKnownAdminPassword") ?? "admin"
        // 正式目录名（这时 TMDB 已经通了，能拿到 `剧名 (年份) {tmdb-id}`）
        let official = await ResourceCenter.shared.resolvedFolderName(name, kind: folder == .movie)
        let target = official.isEmpty ? normalizeShowFolder(name) : official

        // 刚存进来的目录可能还叫老名字（`完美世界`），而我们要改成 `完美世界 (2021) {tmdb-124003}`。
        // 以前只拿新名字去找目录，找不到就报「目录不存在」、静默跳过 → 用户看到「根本没改名」。
        // 现在：先用老名字整理一遍（文件改名 + 目录改名），再用新名字确认一遍。
        // 整理之前先合并重复目录：同一部剧只允许一个文件夹。
        // 用户看到「剧集里有两个谷雨、其中一个空的」就是这个原因。
        if let client0 = Optional(QuarkClient(cookie: ResourceCenter.shared.quarkCookie)) {
            let rootId = ResourceCenter.shared.rootFid.isEmpty ? "0" : ResourceCenter.shared.rootFid
            if let cat = try? await client0.findOrCreateFolder(name: folder.rawValue, parentId: rootId) {
                let dirs = (try? await client0.listAllItems(directoryId: cat)) ?? []
                let bareName = normalizeShowFolder(name)
                var candidates: [QuarkItem] = []
                for d in dirs where d.isDir {
                    if ShareRules.folderIsShow(d.name, show: target)
                        || ShareRules.folderIsShow(d.name, show: bareName) {
                        candidates.append(d)
                    }
                }
                if let primary = candidates.min(by: { $0.name.count < $1.name.count }) {
                    await mergeDuplicateFolders(into: primary, categoryId: cat,
                                                showName: target, client: client0)
                }
            }
        }
        var notes: [String] = []
        var renamed = false
        var finalName = target
        if folder == .movie {
            // 电影：沿用片名规则（片名 = 文件夹名，多部按部号）
            for candidate in ([normalizeShowFolder(name), target].filter { !$0.isEmpty }) {
                let r = await TimedRename.organize(folder: folder, currentName: candidate,
                                                   username: user, password: pass)
                notes.append("\(candidate): \(r.replacingOccurrences(of: "\n", with: " / "))")
                if r.contains("改名") || r.contains("→") || r.contains("已全部符合") || r.contains("没有视频") {
                    renamed = !r.contains("目录不存在") && !r.contains("读取失败") && !r.contains("失败：")
                    break
                }
            }
        } else {
            // 剧集：走「手动改名」规则 —— 只改名，不搬文件、不删任何文件、不会按电影规则改。
            // （以前这里调 TimedRename：TMDB 一判成电影就把整部剧按片名规则改，还顺手删掉"重复"文件。）
            let client = QuarkClient(cookie: ResourceCenter.shared.quarkCookie)
            let rootId = ResourceCenter.shared.rootFid.isEmpty ? "0" : ResourceCenter.shared.rootFid
            if let cat = try? await client.findOrCreateFolder(name: folder.rawValue, parentId: rootId) {
                // 目录名不按 TMDB 改（用户的规矩：文件夹写什么里面就改什么），只改里面的文件
                let r = await ManualOrganize.organizeTV(showName: normalizeShowFolder(name),
                                                        officialName: "",
                                                        client: client,
                                                        categoryId: cat)
                notes.append(r.note)
                renamed = r.renamed && !r.note.contains("目录不存在")
                if !r.finalName.isEmpty { finalName = r.finalName }
                if !r.lines.isEmpty {
                    notes.append(contentsOf: r.lines.map { "  " + $0 })
                }
            } else {
                notes.append("目录不存在（\(folder.rawValue)/\(normalizeShowFolder(name))）")
            }
            _ = client
        }
        let summary = notes.joined(separator: "\n")
        TimedScheduler.shared.log("转存后整理 \(title)：\(summary.replacingOccurrences(of: "\n", with: " / "))")
        DistLog.write("organize \(title): \(summary.replacingOccurrences(of: "\n", with: " / "))")
        return (finalName, renamed, summary)
    }

    /// 手动剧集链接的一次更新检查：固定转存用户给的那条分享，发现新集才保存。
    ///
    /// 用户的要求：「设置每天检查更新我手动放进去的链接，有更新你就保存并跟进改名」。
    /// 和自动追更的区别只有一点：**不去资源站重新搜**，就用用户自己填的链接。
    @MainActor
    static func checkManualSeriesLink(_ share: ResourceCenter.ManualShare,
                                      center centerParam: ResourceCenter? = nil,
                                      skipRange: ClosedRange<Int>? = nil) async -> Outcome {
        let center = centerParam ?? .shared
        let result = ResourceSearch.Result(provider: "quark", url: share.url,
                                           passcode: "", title: share.title,
                                           datetime: "", site: "manual")
        let range = skipRange ?? share.watchedRange
        // 「更新」只补目录里还没有的集：先读一下目标文件夹里已有的集号
        var have: Set<EpKey>? = nil
        if let client = Optional(QuarkClient(cookie: center.quarkCookie)) {
            let rootId = center.rootFid.isEmpty ? "0" : center.rootFid
            if let cat = try? await client.findOrCreateFolder(name: share.folder.rawValue, parentId: rootId),
               let show = try? (await showFolderId(share.title, categoryId: cat, client: client)).id {
                // 连季子目录一起数，而且按「季 + 集」认：只有第一季第 1 集时，第二季第 1 集照样要补
                have = await existingEpisodes(client: client, directoryId: show, season: 0)
            }
        }
        return await transfer(result, folder: share.folder, showTitle: share.title,
                              center: center,
                              skipRange: range,
                              skipText: share.watchedRangeText,
                              manualImport: true,
                              skipSeason: share.watchedSeason,
                              partsEnabled: share.watchedEnabled,
                              watchedParts: share.watchedPartsText,
                              haveEpisodes: have,
                              onlyNewerThan: have?.max())
    }

    /// 把集号压成「2、3、4–7、9」这样的人话。
    static func compactList(_ nums: [Int]) -> String {
        guard !nums.isEmpty else { return "（无）" }
        var out: [String] = []
        var start = nums[0], prev = nums[0]
        for n in nums.dropFirst() {
            if n == prev + 1 { prev = n; continue }
            out.append(start == prev ? "\(start)" : "\(start)–\(prev)")
            start = n; prev = n
        }
        out.append(start == prev ? "\(start)" : "\(start)–\(prev)")
        return out.joined(separator: "、")
    }

    /// 目录里「集号 → 实际文件名」的缓存，推送时用来写清楚每集叫什么。
    static func cacheEpisodeNames(organizedAs: String, names: [String]) {
        guard !organizedAs.isEmpty, !names.isEmpty else { return }
        var map: [String: String] = [:]
        for n in names {
            for e in episodes(in: n) { map["\(e)"] = n }
        }
        guard !map.isEmpty else { return }
        UserDefaults.standard.set(map, forKey: "epNameCache_\(organizedAs)")
    }

    static func episodeFileName(organizedAs: String, episode: Int) -> String? {
        guard !organizedAs.isEmpty else { return nil }
        let map = UserDefaults.standard.dictionary(forKey: "epNameCache_\(organizedAs)") as? [String: String]
        return map?["\(episode)"]
    }

    /// 成功之后给人看的一句话：存了哪几集、落在哪个目录、用的是哪条链接
    static func successSummary(_ o: Outcome) -> String {
        var lines: [String] = []
        // 第一行永远是「存进哪、新增几集、还缺几集」，用户点开通知就知道发生了什么
        if !o.message.isEmpty { lines.append(o.message) }

        // 新增的每一集都写清楚：第几季第几集 + 落到的文件名
        let keys = o.addedKeys
        if !keys.isEmpty {
            var nameByKey: [EpKey: String] = [:]
            for n in o.addedFiles {
                if let k = EpKey.from(fileName: n) { nameByKey[k] = n }
            }
            let before = o.allKeys.filter { !Set(keys).contains($0) }
            if before.isEmpty {
                lines.append("原来 0 集（第一次转存）")
            } else {
                lines.append("原来有 \(before.count) 集：")
                lines.append(contentsOf: before.map { "  \($0.text)" })
            }
            lines.append("这次新增 \(keys.count) 集：")
            for k in keys {
                if let n = nameByKey[k] {
                    lines.append("  \(k.text)  \(n)")
                } else {
                    lines.append("  \(k.text)")
                }
            }
        } else if o.addedEpisodes.isEmpty {
            if !o.message.contains("没有重复保存") { lines.append("目录里本来就有这些集，没有重复保存。") }
        } else {
            // 老数据（没有季信息）：至少把集号列清楚
            let eps = o.addedEpisodes
            let before = o.allEpisodes.filter { !eps.contains($0) }
            lines.append(before.isEmpty ? "原有 0 集（第一次转存）"
                                        : "原有 \(before.count) 集：\(Self.compactList(before))")
            lines.append("新增 \(eps.count) 集：")
            for e in eps {
                if let name = Self.episodeFileName(organizedAs: o.organizedAs, episode: e) {
                    lines.append("  第 \(e) 集 → \(name)")
                } else {
                    lines.append("  第 \(e) 集")
                }
            }
        }
        if !o.organizedAs.isEmpty { lines.append("目录：\(o.organizedAs)") }
        if !o.allKeys.isEmpty {
            let seasons = Set(o.allKeys.map(\.season))
            if seasons.count > 1 {
                let grouped = Dictionary(grouping: o.allKeys, by: \.season)
                let parts = grouped.keys.sorted().map { s -> String in
                    let eps = grouped[s]!.map(\.episode).sorted()
                    return "第 \(s) 季 \(eps.count) 集（第 \(eps.first ?? 0)–\(eps.last ?? 0) 集）"
                }
                lines.append("目录里现在共 \(o.allKeys.count) 集：" + parts.joined(separator: "，"))
            } else if let all = o.allKeys.map(\.episode).max(), all > 0 {
                lines.append("目录里现在到第 \(all) 集，共 \(o.allKeys.count) 集")
            }
        } else if let all = o.allEpisodes.max(), all > 0 {
            lines.append("目录里现在到第 \(all) 集，共 \(o.allEpisodes.count) 集")
        }
        if !o.usedURL.isEmpty { lines.append("用的分享：\(o.usedURL)") }
        if o.message.isEmpty && o.addedEpisodes.isEmpty && o.addedKeys.isEmpty && o.organizedAs.isEmpty {
            lines.append("这次没有新增内容（链接失效 / 目录已齐）")
        }
        if o.switched > 0 { lines.append("中途换过 \(o.switched) 条链接（前几条没更新）") }
        return lines.joined(separator: "\n")
    }

    /// 目录里现在真正的视频文件（用的是**整理后的最终文件名**）。
    /// 推送文案必须读它，不能只靠缓存：改名之后缓存里的旧名字就对不上了。
    @MainActor
    static func finalFiles(folder: ResourceCenter.MediaFolder, showName: String) async -> [QuarkItem] {
        guard !showName.isEmpty, ResourceCenter.shared.isQuarkConnected else { return [] }
        let client = QuarkClient(cookie: ResourceCenter.shared.quarkCookie)
        let rootId = ResourceCenter.shared.rootFid.isEmpty ? "0" : ResourceCenter.shared.rootFid
        guard let cat = try? await client.findOrCreateFolder(name: folder.rawValue, parentId: rootId) else { return [] }
        let list = (try? await client.listAllItems(directoryId: cat)) ?? []
        let dirs = list.filter(\.isDir)
        guard let dir = dirs.first(where: { $0.name == showName })
                ?? dirs.first(where: { ShareRules.folderIsShow($0.name, show: showName) }) else { return [] }
        return await listVideos(client: client, directoryId: dir.fid)
    }

    /// 统一的推送正文（详细版）。
    ///
    /// 用户的硬要求：「每一条推送都要写清楚」——
    ///   · 原来有多少集，每一集叫什么名字
    ///   · 这次新增多少集，每一集叫什么名字
    ///   · 现在总共多少集、放在哪个目录、改名有没有完成
    ///
    /// 以前「更新」那条推送只有「已转存 40 项：1.mkv、2.mkv、3.mkv」——
    /// 只列前三个文件，既看不出更新了几集，也不知道每集落成了什么名字。
    @MainActor
    static func pushSummary(outcome: Outcome,
                            folder: ResourceCenter.MediaFolder,
                            finalName: String,
                            renamed: Bool? = nil,
                            extra: [String] = []) async -> String {
        let name = finalName.isEmpty ? outcome.organizedAs : finalName
        var lines: [String] = []

        if folder == .tv {
            // 目录里现在到底是哪几集、每集叫什么。按「季 + 集」列，季子目录里的也算上。
            let files = await currentEntries(folder: folder, showName: name)
            var entries: [(key: EpKey, name: String)] = []
            var seen = Set<EpKey>()
            for f in files {
                guard let key = f.key else { continue }
                // 同一集可能有多份不同清晰度：只写一份，免得看着像存了两集
                guard seen.insert(key).inserted else { continue }
                entries.append((key, f.name))
            }
            entries.sort { $0.key < $1.key }
            let added = Set(outcome.addedKeys)
            let old = entries.filter { !added.contains($0.key) }
            let fresh = entries.filter { added.contains($0.key) }
            let multiSeason = Set(entries.map(\.key.season)).count > 1

            func line(_ e: (key: EpKey, name: String)) -> String {
                let head = multiSeason ? e.key.text : "第 \(e.key.episode) 集"
                return e.name.isEmpty ? "  \(head)" : "  \(head)  \(e.name)"
            }

            if entries.isEmpty {
                lines.append(outcome.message)
                if !outcome.addedFiles.isEmpty {
                    // 目录读不到时退一步：至少把这次新落盘的文件名列出来
                    lines.append("这次新增的文件：")
                    lines.append(contentsOf: outcome.addedFiles.map { "  \($0)" })
                }
            } else {
                if old.isEmpty {
                    lines.append("原来 0 集（第一次转存）")
                } else {
                    lines.append("原来有 \(old.count) 集：")
                    lines.append(contentsOf: old.map(line))
                }
                if fresh.isEmpty {
                    lines.append("这次没有新增（目录里已有的集不重复存）")
                } else {
                    let totalNew = fresh.count
                    lines.append("这次新增 \(totalNew) 集：")
                    lines.append(contentsOf: fresh.map(line))
                }
                lines.append("现在共 \(entries.count) 集，最大到第 \(entries.map(\.key.episode).max() ?? 0) 集")
            }
            let extras = files.filter { $0.key == nil }.map(\.name)
            if !extras.isEmpty {
                lines.append("没有集号的文件 \(extras.count) 个：")
                lines.append(contentsOf: extras.prefix(20).map { "  \($0)" })
            }
        } else {
            // 电影：没有集号概念，就把目录里现在的文件全列出来
            let files = await currentEntries(folder: folder, showName: name).map(\.name)
            let names = files.isEmpty ? outcome.addedFiles : files
            if names.isEmpty {
                lines.append(outcome.message)
            } else {
                lines.append("这次新增 \(outcome.addedFiles.count) 个文件，现在目录里共 \(names.count) 个：")
                lines.append(contentsOf: names.map { "  \($0)" })
            }
        }

        if !name.isEmpty { lines.append("目录：\(folder.rawValue)/\(name)") }
        if let renamed { lines.append(renamed ? "Infuse 改名：已完成" : "Infuse 改名：待补（下次会再试）") }
        if !outcome.usedURL.isEmpty { lines.append("用的分享：\(outcome.usedURL)") }
        if outcome.switched > 0 { lines.append("中途换过 \(outcome.switched) 条链接（前面的分享没更新）") }
        lines.append(contentsOf: extra)
        return lines.joined(separator: "\n")
    }

    /// 目录里现在每个视频的名字 + (季, 集)。季子目录里的文件按目录名算季。
    @MainActor
    static func currentEntries(folder: ResourceCenter.MediaFolder,
                               showName: String) async -> [(name: String, key: EpKey?)] {
        guard !showName.isEmpty, ResourceCenter.shared.isQuarkConnected else { return [] }
        let client = QuarkClient(cookie: ResourceCenter.shared.quarkCookie)
        let rootId = ResourceCenter.shared.rootFid.isEmpty ? "0" : ResourceCenter.shared.rootFid
        guard let cat = try? await client.findOrCreateFolder(name: folder.rawValue, parentId: rootId) else { return [] }
        let list = (try? await client.listAllItems(directoryId: cat)) ?? []
        let dirs = list.filter(\.isDir)
        guard let dir = dirs.first(where: { $0.name == showName })
                ?? dirs.first(where: { ShareRules.folderIsShow($0.name, show: showName) }) else { return [] }
        return await collectFiles(client: client, directoryId: dir.fid, season: 0)
    }

    /// 手动链接转存完的收尾：整理改名 → 记缓存 → 生成详细推送正文。
    /// 「添加并转存」「更新」两个入口共用，保证推送文案完全一致。
    @MainActor
    static func finishManualUpdate(share: ResourceCenter.ManualShare,
                                   outcome: Outcome,
                                   center centerParam: ResourceCenter? = nil) async -> (renamed: Bool, name: String, body: String) {
        let center = centerParam ?? .shared
        let organized = await organizeAfterTransfer(folder: share.folder, name: share.title, title: share.title)
        let name = organized.name.isEmpty ? share.title : organized.name
        let files = await finalFiles(folder: share.folder, showName: name)
        cacheEpisodeNames(organizedAs: name, names: files.map(\.name))
        center.updateManualShare(id: share.id, lastImportedAt: Date(),
                                 error: organized.renamed ? "" : "转存成功，但改名待补")
        var o = outcome
        o.organizedAs = name
        let body = await pushSummary(outcome: o, folder: share.folder, finalName: name, renamed: organized.renamed)
        return (organized.renamed, name, body)
    }

    /// 转存后收拾目录的结果。
    struct TidyResult {
        /// 这次真正新增的集号
        var added: Set<Int> = []
        /// 收拾完目录里全部的集号
        var allEpisodes: [Int] = []
        var maxEpisode: Int = 0
        /// 留下来的文件总字节数
        var addedBytes: Int64 = 0
        /// 删掉了几个不属于这部剧的文件
        var removed: Int = 0
    }

    /// 转存完收拾目录。
    ///
    /// 用户定的原则（原话）：
    ///   「以防之前的分享链接不更新了，定时巡检的时候换别的链接，
    ///     但是文件还是要保存到之前的文件夹里面 —— 只要不同链接、不同次数保存
    ///     都是进同一个文件夹，只要里面文件视频集数不重复就行了。」
    ///
    /// 用户最新规则：外层搜索名确认后，内层名字不管写成什么都不能当「别的剧」删。
    /// 所以这里只做两件事，绝不因为「名字看着不像」就删东西：
    ///   1. 同一集有多份（`287.mp4` + `287-4K.高码率.mp4`）→ 只留体积最大的那份
    ///   2. 明确不属于剧集的文件（.apk / .jpg / .txt / .url / 压缩包外的说明文件、
    ///      太小的视频）→ 删掉
    /// 认不出集号的文件（`完美世界 4K.mp4`、`预告.mp4`、被改名成乱名的正片）**保留**——
    /// 那是正片或缺信息，不能丢。
    /// 无集号文件是不是「同一部」：去掉扩展名、结尾的 (1)(2)… 自动去重序号后比对。
    /// 剧场版「魔法帝之剑…(1).mp4 …(56).mp4」会归一成同一个 key，只留最大那份。
    private static func sameNoEpisodeKey(_ a: String, _ b: String) -> Bool {
        func key(_ s: String) -> String {
            var x = (s as NSString).deletingPathExtension
            while let re = try? NSRegularExpression(pattern: #"\s*\(\d+\)\s*$"#),
                  let m = re.firstMatch(in: x, range: NSRange(x.startIndex..., in: x)),
                  let r = Range(m.range, in: x) {
                x = String(x[..<r.lowerBound])
            }
            return x.lowercased().trimmingCharacters(in: .whitespaces)
        }
        return key(a) == key(b)
    }

    /// 存量清理用的增强集号识别：除标准 episodeFromName 外，还认「剧名 + 数字 + (n)」这种
    /// 资源站常见的写法（`黑色五叶草170(2).mp4` = 第一季第 170 集）。
    /// 只用于「按外层集数筛超号」，不用于改名，避免影响正常命名。
    private static func episodeForOuterLimit(_ name: String) -> Int? {
        if let ep = EpisodePick.episodeFromName(name), ep > 0 { return ep }
        var s = (name as NSString).deletingPathExtension
        // 去掉结尾的 (1)(2)… 自动去重序号
        while let re = try? NSRegularExpression(pattern: #"\s*\(\d+\)\s*$"#),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range, in: s) { s = String(s[..<r.lowerBound]) }
        // 末尾数字当集号：`黑色五叶草170` → 170
        if let re = try? NSRegularExpression(pattern: #"(\d{1,4})\s*$"#),
           let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let r = Range(m.range(at: 1), in: s),
           let v = Int(s[r]), v > 0, v < 3000 { return v }
        return nil
    }

    @MainActor
    static func tidyAfterTransfer(_ outcome: Outcome,
                                  folder: ResourceCenter.MediaFolder,
                                  showName: String,
                                  client: QuarkClient,
                                  before: Set<Int>,
                                  pick: EpisodePick?,
                                  outerLimit: Int = 0) async -> TidyResult {
        var out = TidyResult()
        guard let items = try? await client.listAllItems(directoryId: outcome.targetFid) else {
            out.added = before
            return out
        }
        // 1. 先按「要不要」分组
        var kept: [QuarkItem] = []
        var deleteFids: [String] = []       // 垃圾/过小/选集之外：仍然受「已有集不删」保护
        var dupDeleteFids: [String] = []    // 超号/无集号/被更大版本比下去的：不受保护，一律删
        var byEpisode: [Int: QuarkItem] = [:]
        var noEpisode: [QuarkItem] = []
        // 外层写了「更 N 集」时：认集号范围 1…N。超号（第一季 165、全系列 171）和
        // 无集号（剧场版/特别篇）都不是这部剧的当季正片，归到 dupDeleteFids 清掉。
        let limit = outerLimit
        for it in items where !it.isDir {
            // 集号识别用宽松版：既认 s01e05 / 01繁，也认「剧名+数字+(n)」
            // （黑色五叶草001(2).mp4 = 第1集）。两批同集只有用同一个集号才能合并去重。
            let ep = episodeForOuterLimit(it.name)
            // 只是「明显不是视频/字幕」的垃圾文件才删
            if isJunkFile(it.name) { deleteFids.append(it.fid); continue }
            // 太小的视频（< 50MB）= 短剧/片段，转存后清理时一并删掉
            if isTooSmall(it.name, size: it.size) { deleteFids.append(it.fid); continue }
            // 外层集数上限：超号 / 无集号一律清掉（不受「已有集不删」保护）
            if limit > 0, folder != .movie {
                if let loose = ep {
                    // 认出的集号（含「剧名+数字+(n)」）超范围 → 删（第一季 165、全系列 171）
                    if loose < 1 || loose > limit { dupDeleteFids.append(it.fid); continue }
                } else {
                    // 认不出集号：剧场版 / 特别篇 / 无集号，不是 1…N 的正片。
                    // 只删视频（字幕 .srt/.ass 等无集号文件保留，避免误伤）
                    if isVideo(it.name) { dupDeleteFids.append(it.fid); continue }
                }
            }
            // 选了集：只留选中的；认不出集号的一律留
            if let pick, !pick.wantsAll, let ep, !pick.contains(ep) {
                deleteFids.append(it.fid); continue
            }
            if let ep {
                // 同一集两份：留体积大的。用户最新规则：「同名也做去重，保留文件最大的一个」。
                // 被比下去的那份放进 dupDeleteFids——即使它以前就在目录里，也允许删：
                // 因为同集更大的那份会留下，绝不会「丢集」。这正是「网盘已有这部剧时，
                // 新分享里更大的版本能替换旧的」的关键（旧逻辑把它保护起来，导致一直转存没变化）。
                if let prev = byEpisode[ep] {
                    if it.size > prev.size {
                        dupDeleteFids.append(prev.fid)
                        byEpisode[ep] = it
                    } else {
                        dupDeleteFids.append(it.fid)
                    }
                } else {
                    byEpisode[ep] = it
                }
            } else {
                // 无集号（limit=0 或字幕）：同名归一后只留体积最大的一份。
                // 实测事故：剧场版「魔法帝之剑」被夸克自动加了 (1)…(56)，目录里躺了 56 份。
                if let prevIdx = noEpisode.firstIndex(where: { sameNoEpisodeKey($0.name, it.name) }) {
                    let prev = noEpisode[prevIdx]
                    if it.size > prev.size {
                        dupDeleteFids.append(prev.fid)
                        noEpisode[prevIdx] = it
                    } else {
                        dupDeleteFids.append(it.fid)
                    }
                } else {
                    noEpisode.append(it)
                }
            }
        }
        kept = Array(byEpisode.values) + noEpisode
        // 垃圾/过小/选集之外：以前就在目录里的集依旧不删（保护用户已有文件）。
        let beforeKeptFids = Set(items.filter { it in
            guard let ep = EpisodePick.episodeFromName(it.name) else { return false }
            return before.contains(ep)
        }.map(\.fid))
        let safeDelete = deleteFids.filter { !beforeKeptFids.contains($0) } + dupDeleteFids
        if !safeDelete.isEmpty, (try? await client.delete(fids: safeDelete)) != nil {
            out.removed = safeDelete.count
            TimedRename.logError("\(showName)：去重清掉 \(safeDelete.count) 个较小/重复集（保留每集最大的一份）")
        }
        var eps: Set<Int> = Set(byEpisode.keys)
        for it in items where before.contains(EpisodePick.episodeFromName(it.name) ?? -1) { eps.insert(EpisodePick.episodeFromName(it.name)!) }
        out.added = eps.subtracting(before)
        out.allEpisodes = eps.sorted()
        out.maxEpisode = eps.max() ?? 0
        out.addedBytes = kept.reduce(Int64(0)) { $0 + $1.size }
        return out
    }

    /// 太小的视频文件不收：**低于 50MB 一律当短剧/片段丢掉**。
    ///
    /// 这条线原来是 300MB，来源是用户早期「仙逆短剧 400MB 以下别收录」的规则。
    /// 但资源站上大量正常动漫/剧集是压缩版：`龙珠超：比鲁斯 更新至第10集` 整包约 1GB，
    /// 平均每集只有 80~120MB。300MB 会把这种**整包正片**整条筛空，
    /// 用户看到的就是「一直转存、网盘里没有新增」。
    ///
    /// 用户网盘里真正的短剧垃圾是 4~21MB；50MB 仍能挡掉它们，
    /// 又能放行 80~120MB 的压缩正片。电影的片段化另有 `looksLikeClips` 规则兜底。
    static let minVideoBytes: Int64 = 50 * 1024 * 1024

    /// 这个文件是「太小的视频」吗（< 50MB）。非视频文件不算，交给别的规则处理。
    static func isTooSmall(_ name: String, size: Int64) -> Bool {
        guard isVideo(name) else { return false }
        return size > 0 && size < minVideoBytes
    }

    /// 明显不是这部剧内容的文件：安装包、图片、网页、说明、种子
    static func isJunkFile(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["apk", "ipa", "exe", "jpg", "jpeg", "png", "gif", "webp", "bmp", "txt", "url", "htm",
            "html", "pdf", "torrent", "swf", "ds_store"].contains(ext) { return true }
        // 压缩包：资源中心里默认跳过（Infuse 改名工具另有自己的开关，互不影响）
        if skipArchivesInResourceCenter, isArchive(name) { return true }
        if name.lowercased().contains("盘搜") || name.contains("汁源") || name.contains("公众号")
            || name.contains("加群") || name.contains("广告") { return true }
        return false
    }

    /// 文件名里有没有**任何**指向这部剧的根据。
    ///
    /// 用户最新规则（覆盖以前的「内外互证」）：
    ///   「链接外面是我搜索的名字就行；他们为了规避夸克审查会把里面名字改成别的，
    ///     这个不用过滤。外面是我搜索的名字就行了，不管里面是什么名字都按我搜索的剧名算，
    ///     里面有多少集就按我现在的改名规则走。」
    ///
    /// 所以只要外层资源站标题已经确认是这部剧，这里直接放行：
    /// 内层文件名不再参与「是不是这部剧」的判断。垃圾文件、非视频、体积过小、
    /// 集号超过 TMDB 总集数、选集规则仍在各自那一步处理，和文件名无关。
    ///
    /// 外层标题没确认时，才退回旧的保守规则，避免把明显无关的分享收进来。
    static func hasEvidence(_ fileName: String, show: String, outerConfirmed: Bool) -> Bool {
        // 外层标题 = 用户搜索的剧名 → 内层叫什么一律按这部剧处理。
        if outerConfirmed { return true }

        let pure = String(showPureName(show).filter { isCJK($0) })
        guard pure.count >= 2 else { return true }

        // ① 内层名自己就指向这部剧。
        if belongsToShow(fileName, pureName: pure) { return true }
        // 形近字/拼音伪装（`X 佡屰`、`W.m慌蒂`）也认，但同样受字数限制
        if ShareRules.looksLikeMaskedName(fileName, show: show) { return true }

        // ② 内层名里没有任何汉字 = 纯集号（`05.mp4`、`1-4K.mp4`、`269-4K.高码率.mp4`）
        //    这种才需要外层标题来印证：两边都对得上才收。
        let cn = String(fileName.filter { isCJK($0) })
        if cn.isEmpty { return outerConfirmed }

        // ②b 通用章节/画质标记字不算「别的剧名」。
        //     真实事故：分享内层名是 `Dragon Ball Super： Beerus S01E10 - 第 10 集 - 1080p...`
        //     —— 英文剧名 + 唯一的汉字是「第」「集」这种章节标记。旧逻辑把「第集」
        //     当成「有汉字但对不上剧名」→ 整部正确的内容被误杀，一条都存不进。
        //     剔除这些通用字后若没有实质汉字，就按「纯集号」处理，退回外层标题印证。
        let genericMarks: Set<Character> = ["第", "集", "季", "部", "话", "期", "回", "场", "章", "节"]
        let substantive = String(cn.filter { !genericMarks.contains($0) })
        if substantive.isEmpty { return outerConfirmed }

        // ③ 内层名有汉字但对不上这部剧（`修仙逆袭记（79集）.mp4`）→ 明确不是
        return false
    }

    /// 文件名像不像这部剧。
    ///   `完美世界 269-4K.mp4` / `269-4K.高码率.mp4`（纯数字英文）→ 是
    ///   `诛仙 第四季 09.mp4` / `汁源分享.jpg` / `基德盘搜安卓app.apk` → 不是
    /// 找同名目录，没有就建；回传 (fid, 是不是这次刚建的)。
    @MainActor
    static func folderId(_ name: String, parentId: String,
                         client: QuarkClient) async throws -> (id: String, created: Bool) {
        let existing = try await client.listAllItems(directoryId: parentId)
        if let hit = existing.first(where: { $0.isDir && $0.name == name }), !hit.fid.isEmpty {
            return (hit.fid, false)
        }
        return (try await client.createFolder(name: name, parentId: parentId), true)
    }

    /// 找这部剧在网盘里的文件夹：同名/同类只留一个。
    ///
    /// 用户原话：「同一个剧只能有一个文件夹，我搜了两遍完美世界你给我保存成两个」。
    /// 以前每次都用 `剧名 (年份)` 精确匹配，TMDB 断线时存的是 `完美世界`、
    /// 通了之后又建一个 `完美世界 (2021) {tmdb-124003}`，同一部剧就分裂了。
    /// 现在：名字去掉年份/标记/画质后互相包含就算同一部，取已有的那个；多余的空目录清掉。
    @MainActor
    static func showFolderId(_ showName: String, categoryId: String,
                             client: QuarkClient) async throws -> (id: String, created: Bool) {
        let list = (try? await client.listAllItems(directoryId: categoryId)) ?? []
        let dirs = list.filter(\.isDir)
        // 1) 名字完全一样：直接用
        if let same = dirs.first(where: { $0.name == showName }) {
            // 即便名字一样，也可能还有别的重复目录，一并合进来
            await mergeDuplicateFolders(into: same, categoryId: categoryId,
                                        showName: showName, client: client)
            return (same.fid, false)
        }
        // 2) 同一部剧的另一种写法（`完美世界` vs `完美世界 (2021) {tmdb-124003}`）
        //    用 ShareRules.folderIsShow：要求「名字真的像这部剧」，类别目录这种通用名不算
        let same2 = dirs.filter { ShareRules.folderIsShow($0.name, show: showName) }
            .filter { !ShareRules.isGenericFolderName($0.name) }
        if let primary = same2.min(by: { $0.name.count < $1.name.count }) {
            await mergeDuplicateFolders(into: primary, categoryId: categoryId,
                                        showName: showName, client: client)
            return (primary.fid, false)
        }
        return (try await client.createFolder(name: showName, parentId: categoryId), true)
    }

    /// 把同一部剧的重复目录合进主目录，然后删掉空壳。
    ///
    /// 用户的原话：「我的剧集里面怎么有两个谷雨的文件夹，有一个文件夹里面是什么都没有的，
    ///   同一部剧只能有一个文件夹，就算我手动存了链接放了两个谷雨，最后也要只能有一个，
    ///   一个里有 1 到 15 集、一个 5 到 19 集，最后都要放一个文件夹里面，
    ///   也要做去重，同集文件留最大」。
    ///
    /// 以前只「认第一个找到的」，后来的链接因为名字写法不同（带不带 `(2026) {tmdb-…}`）
    /// 又建了一个新目录 —— 于是剧集里出现两个谷雨，其中一个永远是空的。
    ///
    /// 现在的做法：
    ///   1. 找出名字指向同一部剧的所有目录
    ///   2. 把它们的文件全挪进主目录（同名文件留给主目录，重复版本走后面的去重）
    ///   3. 空掉的重复目录删掉
    @MainActor
    static func mergeDuplicateFolders(into primary: QuarkItem, categoryId: String,
                                      showName: String, client: QuarkClient) async {
        let all = (try? await client.listAllItems(directoryId: categoryId)) ?? []
        // 判定「是不是同一部剧」不能只靠 folderIsShow：全角括号写法会漏，
        // 实测 `谷雨` 与 `谷雨（2026）` 就没被判成同一部，空目录一直留着。
        // 这里统一用「去年份/括号/元数据后的纯名互相包含」来比。
        let targetKey = familyKey(showName)
        func sameFamily(_ name: String) -> Bool {
            if name == primary.name { return true }
            if ShareRules.folderIsShow(name, show: showName) { return true }
            if ShareRules.folderIsShow(name, show: primary.name) { return true }
            let k = familyKey(name)
            guard !k.isEmpty, !targetKey.isEmpty else { return false }
            return k == targetKey || k.hasPrefix(targetKey) || targetKey.hasPrefix(k)
        }
        let dups = all.filter { $0.isDir && $0.fid != primary.fid && sameFamily($0.name) }
        guard !dups.isEmpty else { return }
        for dup in dups {
            let kids = (try? await client.listAllItems(directoryId: dup.fid)) ?? []
            let files = kids.filter { !$0.isDir }
            // 主目录里已有的文件名：同名的不再搬（主目录那份优先，后面统一去重留最大）
            let existing = Set(((try? await client.listAllItems(directoryId: primary.fid)) ?? []).map(\.name))
            let moveFids = files.filter { !existing.contains($0.name) }.map(\.fid)
            if !moveFids.isEmpty {
                try? await client.move(fids: moveFids, to: primary.fid)
            }
            // 用户要求：任何情况下同一部剧只能有一个文件夹。
            // 与主目录同名的文件在 dup 里就是重复，先删；剩下全空就删目录。
            var left = (try? await client.listAllItems(directoryId: dup.fid)) ?? []
            let leftovers = left.filter { !$0.isDir && existing.contains($0.name) }
            if !leftovers.isEmpty {
                try? await client.delete(fids: leftovers.map(\.fid))
                DistLog.write("merge-folders: 「\(dup.name)」里 \(leftovers.count) 个文件与主目录同名，按重复删除")
                left = (try? await client.listAllItems(directoryId: dup.fid)) ?? []
            }
            if left.filter({ !$0.isDir }).isEmpty {
                for sub in left.filter({ $0.isDir }) {
                    let inner = (try? await client.listAllItems(directoryId: sub.fid)) ?? []
                    if inner.isEmpty { try? await client.delete(fids: [sub.fid]) }
                }
                try? await client.delete(fids: [dup.fid])
                DistLog.write("merge-folders: 合并重复目录「\(dup.name)」→「\(primary.name)」，搬走 \(moveFids.count) 个文件")
            }
        }
    }

    /// 「同一部剧」比较键：`谷雨`、`谷雨（2026）`、`谷雨 (2026) {tmdb-279155}` 都得到 `谷雨`。
    static func familyKey(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: #"\s*\{[^}]*\}"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s*[（(]\s*(19|20)\d{2}\s*[)）]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s*[【\[]\s*(19|20)\d{2}\s*[】\]]"#, with: "", options: .regularExpression)
        for noise in ["4K", "1080P", "720P", "2160P", "高码率", "高画质", "蓝光", "中字", "国语", "更新"] {
            s = s.replacingOccurrences(of: noise, with: "", options: .caseInsensitive)
        }
        return String(s.filter { isCJK($0) || $0.isLetter || $0.isNumber })
    }

    static func displayKey(_ name: String) -> String {
        ShareRules.key(name)
    }

    /// 把「嵌套/壳目录」收平：`剧集/剧集/完美世界/xxx.mp4`、`完美世界/`完美世界 4K/xxx.mp4`
    /// 里的视频全都挪到 剧集名 这一层，然后删掉空掉的中间目录。
    ///
    /// 夸克分享常见两种套娃：
    ///   1. 分享作者把「剧集」整个文件夹分享出来 → 我们再把「剧集」放进「剧集」
    ///   2. 分享里是「完美世界/完美世界 4K 更新至289集/269-4K.mp4」
    /// 以前只认一张壳（`detail.count == 1` 才拆），多层就原样落进网盘，于是
    /// `剧集/剧集/完美世界/` 里全是乱名文件夹 —— 用户在手机上看到的就是这个。
    /// 返回挪动的文件数。
    @MainActor
    static func tidyNested(_ outcome: Outcome,
                           folder: ResourceCenter.MediaFolder,
                           showName: String,
                           client: QuarkClient,
                           pick: EpisodePick?,
                           madeRootFolder: Bool) async -> Int {
        let rootId = outcome.targetFid
        guard !rootId.isEmpty else { return 0 }
        let pure = showPureName(showName)
        var moved = 0

        // ① 分类目录里同名的一层（剧集/剧集/…）——只在剧名目录是这次新建时处理，
        //    免得动到用户自己已有的同名分类目录。
        if madeRootFolder, let list = try? await client.listAllItems(directoryId: rootId) {
            var taken = list
            for dir in list where dir.isDir && (dir.name == folder.rawValue || dir.name == showName) {
                let kids = (try? await client.listAllItems(directoryId: dir.fid)) ?? []
                for k in kids {
                    if (try? await client.move(fids: [k.fid], to: rootId)) != nil {
                        // 同名冲突时换个名字，绝不覆盖
                        var now = k.name
                        if taken.contains(where: { $0.name == now }) {
                            now = uniqueIn(now, existing: taken)
                            _ = try? await client.rename(fid: k.fid, to: now)
                        }
                        taken.append(QuarkItem(fid: k.fid, name: now, isDir: k.isDir, size: k.size))
                        moved += 1
                    }
                }
                let left = (try? await client.listAllItems(directoryId: dir.fid)) ?? []
                if left.isEmpty { _ = try? await client.delete(fids: [dir.fid]) }
            }
        }

        // ② 剧名目录下的子目录：视频收上来，空目录删掉（最多三层）
        var level = (try? await client.listAllItems(directoryId: rootId)) ?? []
        var depth = 0
        while depth < 3 {
            var subDirs: [QuarkItem] = []
            for d in level where d.isDir {
                subDirs.append(d)
            }
            if subDirs.isEmpty { break }
            var next: [QuarkItem] = []
            for d in subDirs {
                let kids = (try? await client.listAllItems(directoryId: d.fid)) ?? []
                for k in kids {
                    if k.isDir { next.append(k); continue }
                    if let pick, !pick.wantsAll {
                        // 选了集：只把选中的那几集收上来
                        if let ep = EpisodePick.episodeFromName(k.name), !pick.contains(ep) { continue }
                    }
                    if (try? await client.move(fids: [k.fid], to: rootId)) != nil { moved += 1 }
                }
                // 子目录空了就删
                let left = (try? await client.listAllItems(directoryId: d.fid)) ?? []
                if left.isEmpty { _ = try? await client.delete(fids: [d.fid]) }
            }
            level = next
            depth += 1
        }
        _ = pure
        return moved
    }

    static func uniqueIn(_ name: String, existing: [QuarkItem]) -> String {
        let taken = Set(existing.map(\.name))
        if !taken.contains(name) { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for i in 2...99 {
            let cand = ext.isEmpty ? "\(stem) \(i)" : "\(stem) \(i).\(ext)"
            if !taken.contains(cand) { return cand }
        }
        return name
    }

    /// 目录名里的纯剧名：`完美世界 (2021) {tmdb-124003}` → `完美世界`
    static func shareTitleForMessage(_ name: String) -> String { showPureName(name) }

    static func showPureName(_ folderName: String) -> String {
        var s = normalizeShowFolder(folderName)
        s = s.replacingOccurrences(of: #"\s*[\[【(（]\s*(19|20)\d{2}\s*[\]】)）]\s*$"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `完美世界 269-4K.高码率.mp4` 这种先去掉画质词（高码率/蓝光/中字/高画质）再看中文。
    static func belongsToShow(_ fileName: String, pureName: String, otherShows: [String] = []) -> Bool {
        // 就算本剧名不到两个字，也得先把「别的剧」挡掉
        let cn0 = String(fileName.filter { isCJK($0) })
        for other in otherShows where cn0.contains(String(other.filter { isCJK($0) })) {
            return false
        }
        guard pureName.count >= 2 else { return true }
        var clean = fileName
        for noise in ["高码率", "高画质", "高帧率", "蓝光", "原盘", "中字", "中文字幕", "国语", "日语", "粤语",
                      "双语", "无水印", "完整版", "未删减", "重制", "修复", "合集", "全集", "更新"] {
            clean = clean.replacingOccurrences(of: noise, with: "")
        }
        let cn = String(clean.filter { isCJK($0) })
        // 纯数字/英文名（`269-4K.mp4`、`1-4K.mp4`）**自己不能证明任何事**。
        //
        // 用户的原话：「怎么能把没有任何根据的存进去呢」。
        // 以前这里 `return true`（放行），于是仙逆目录里进了 200 多个
        // `1-4K.mp4`、`69 4K.mkv` 这种完全说不清来历的文件。
        // 现在返回 false ——「有没有根据」由外面的 hasEvidence 统一判：
        // 纯集号只有在**外层标题也确认是这部剧**时才收（外部+内部互相印证）。
        if cn.isEmpty { return false }
        // 文件名里写着本剧名，且**总字数没有超出太多**。
        //
        // 用户的原话：「就算是混搭的，也不能超过原剧名的字数」。
        // 真实事故：`修仙逆袭记（79集）.mp4`（一部真人剧）文件名里含「仙逆」二字，
        // 旧逻辑 `cn.contains(pureName)` 直接判成《仙逆》的集，整部真人剧被存了进来。
        // 现在要求汉字数不超过剧名的 2 倍 + 1：
        //   仙逆(2) → 上限 5；`修仙逆袭记`(5) 仍是 5，再用「多余字」兜一次（见下）
        if cn.contains(pureName), cn.count <= pureName.count * 2 + 1 {
            // 多余字不能太多：`修仙逆袭记` 5 字里只有「仙逆」2 字是本剧名，多出 3 个无关字
            let extra = cn.count - pureName.count
            if extra <= max(1, pureName.count / 2) { return true }
        }
        // 文件名里写着分享标题中的**别的剧名** → 这是别的剧的集（`诛仙 09.mp4`、`死灵法师 第3集`）
        for other in otherShows where cn.contains(String(other.filter { isCJK($0) })) {
            return false
        }
        return false
    }
    /// 把「这条分享里确实有用户要的集」的分享挑出来（手动选集时，没这几集的分享不用试）。
    @MainActor
    /// 在候选分享里找**真的含有你要的那几集**的（按选集规则筛，apk/jpg/别的剧不算）。
    /// 用户的要求：选了 3、4、5、6、7 就只找有这几集的分享，没有就别存。
    /// 顺带把「每条分享里有哪几集」记进 `report`，找不到时能给准确提示。
    /// 打开一条分享，读出里面实际最大的集号。外层标题没写集数时靠它补真值。
    static func probeMaxEpisode(url: String, client: QuarkClient? = nil) async -> Int? {
        guard let parsed = QuarkClient.parseShareURL(url) else { return nil }
        let c = client ?? QuarkClient(cookie: ResourceCenter.shared.quarkCookie)
        guard let stoken = try? await c.shareToken(pwdId: parsed.pwdId, passcode: parsed.passcode),
              let files = try? await c.shareTree(pwdId: parsed.pwdId, stoken: stoken) else { return nil }
        return files.filter { !$0.isDir }.compactMap { ShareRules.episode(from: $0.name) }.max()
    }

    private static func sharesContaining(_ pick: EpisodePick,
                                         queue: [ResourceSearch.Result],
                                         client: QuarkClient,
                                         limit: Int = 40,
                                         show: String = "",
                                         report: inout [String: Set<Int>]) async -> [ResourceSearch.Result] {
        var out: [ResourceSearch.Result] = []
        // 选集探测只看集号：外层搜索结果已经确认是这部剧，内层名字不改也不影响命中。
        let rules = ShareRules.filter(pick: pick, trustOuterTitle: true)
        let want = ShareRules.key(show)
        // 先剔掉明显不是这部剧的分享（如「拼命科举成状元…（999集）AI短剧」）：
        // 这类分享随便就有几百集，按集号探测必命中，实际转存时却因剧名不符被整条跳过，
        // 还会把真正有目标集的分享挤出探测名额。标题没写剧名（纯数字/纯更新进度）的照常放行。
        let ordered = queue
            .filter { r in
                if r.isMegaPack { return false }
                guard !want.isEmpty else { return true }
                let title = r.title
                let looksLikeOtherShow = !ShareRules.belongs(title, show: show)
                    && (title.localizedCaseInsensitiveContains("短剧")
                        || title.localizedCaseInsensitiveContains("AI")
                        || ResourceSearch.Result.maxEpisode(in: title) >= 300)
                return !looksLikeOtherShow
            }
            .sorted { a, b in
                // 标题标了集数的优先，同样集数下标题含剧名的优先，再按时间新
                let ea = ShareRules.belongs(a.title, show: show)
                let eb = ShareRules.belongs(b.title, show: show)
                if ea != eb { return ea }
                let ca = ResourceSearch.Result.maxEpisode(in: a.title)
                let cb = ResourceSearch.Result.maxEpisode(in: b.title)
                if ca != cb { return ca > cb }
                return a.datetime > b.datetime
            }
        var probedCount = 0
        for r in ordered.prefix(limit) {
            guard let parsed = QuarkClient.parseShareURL(r.url),
                  let stoken = try? await client.shareToken(pwdId: parsed.pwdId, passcode: parsed.passcode),
                  let files = try? await client.shareTree(pwdId: parsed.pwdId, stoken: stoken) else { continue }
            probedCount += 1
            // 记录这条分享里「这部剧」有哪些集（不按选集过滤，用来给准确提示）
            let all = Set(files.filter { !$0.isDir && (show.isEmpty || ShareRules.belongs($0.name, show: show)) }
                .compactMap { ShareRules.episode(from: $0.name) })
            report[r.url] = all
            let hit = Set(files.filter { !$0.isDir && rules.accepts($0.name, show: show) }
                .compactMap { ShareRules.episode(from: $0.name) })
            if !hit.isEmpty { out.append(r) }
        }
        let allFound = report.values.flatMap { $0 }.sorted()
        DistLog.write("shares-containing 《\(show)》 probed=\(probedCount) hit=\(out.count) want=\(pick.summary) found=\(allFound.prefix(30).map(String.init).joined(separator: ","))")
        return out
    }

    /// 同一集只留一份：目录里出现同一集号（同清晰度）的多个文件时，
    /// 保留体积最大的（通常是画质/码率最高的那份），其余删掉。
    /// 不同清晰度（1080P / 4K）各留一份，绝不因为「集号相同」把 4K 版删了。
    @MainActor
    static func dedupeEpisodes(showId: String, show: String, client: QuarkClient, keep: Set<Int> = []) async {
        guard let items = try? await client.listAllItems(directoryId: showId) else { return }
        struct V { let item: QuarkItem; let ep: Int; let quality: String }
        var byEpQ: [String: [V]] = [:]
        for it in items where !it.isDir {
            guard let ep = AppModel.episodeNumber(it.name) else { continue }
            let q = TimedRename.qualitySuffix(it.name, show: show, season: 1, episode: ep)
            byEpQ["\(ep)|\(q)", default: []].append(V(item: it, ep: ep, quality: q))
        }
        var toDelete: [String] = []
        func hasHan(_ s: String) -> Bool {
            s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
        }
        for (_, group) in byEpQ where group.count > 1 {
            // 体积最大的优先（用户最新规则：「去重，保存文件最大的一个」）。
            // 体积相同才用中文名做并列裁决。以前是中文名优先、哪怕它小一点，已按用户要求改。
            let sorted = group.sorted { a, b in
                if a.item.size != b.item.size { return a.item.size > b.item.size }
                return hasHan(a.item.name) && !hasHan(b.item.name)
            }
            toDelete += sorted.dropFirst().map(\.item.fid)
        }
        guard !toDelete.isEmpty else { return }
        if (try? await client.delete(fids: toDelete)) != nil {
            TimedRename.logError("\(show)：转存后发现 \(toDelete.count) 个重复集，已体积最大优先、只保留一份")
        }
    }

    /// 按分数排出「试用顺序」。
    /// 分数考虑：标题相关度（中文 > 拼音缩写）、集号是否超过 TMDB 总集数、
    /// 是否合集包、是否已经转存过、以及「集号是不是比本地更新」。
    @MainActor
    static func ranked(candidates: [ResourceSearch.Result],
                       title: String,
                       haveEpisodes: Set<Int>,
                       alreadySaved: Set<String>,
                       policy: EpisodePolicy,
                       ignoreUsed: Bool = false,
                       pick: EpisodePick? = nil) async -> [ResourceSearch.Result] {
        let expected = await expectedEpisodes(title: title)
        let newestLocal = haveEpisodes.max() ?? 0

        var scored: [(r: ResourceSearch.Result, s: Double, ep: Int)] = []
        // ===== 合集一律不要 =====
        //
        // 用户的原话：「合集永远不要了，就是一个文件里面有好多部剧的」。
        //
        // 为什么必须整条排除，而不是降分：合集里夹着别的剧，程序只按文件名挑「本剧的集」，
        // 但**文件名本身就不可信**——实测证据：
        //   搜「完美世界」第一条：`#完美世界（2024）4K 更新至289集…#诛仙 第四季…`
        //   搜「仙逆」  第一条：`星期一 动漫仙逆 更163集…uc: : 一斩苍穹…: 成也萧河…`
        // 这两条都同时挂着好几部剧，存进来的「完美世界」「仙逆」里就混进了
        // 别的东西（用户看到的「里面全部的文件都不是仙逆」）。
        //
        // 以前这里只 `s -= 25` 降分，合集照样能排上来、照样被存 → 就是上面那个结果。
        // 现在直接 continue，合集连候选都不进。
        // 历史链接只降权，绝不排除：资源站失效率很高，但某条旧链接也可能仍是唯一活链。
        // 过去这里 `!alreadySaved.contains(r.url)` 会让它们彻底消失，后面再也试不到。
        for r in candidates where r.isQuark {
            if r.isMegaPack || isMultiShowBundle(r.title) { continue }   // 多剧合集：整条不要
            let strength = matches(r.title, target: title)
            // 标题匹配弱的候选也保留在队尾，交给后续“内部文件 + AI + TMDB”三重验证。
            // 不能只因资源站外层标题写法怪就让活链永远没有尝试机会。
            let ep = maxEpisode(in: r.title)
            var s = Double(r.score) + Double(strength ?? 0) * 25
            if strength == nil { s -= 80 }
            if alreadySaved.contains(r.url) && !ignoreUsed { s -= 35 }
            if looksLikeFullPack(r.title) { s -= 10 }
            // TMDB 分季总集数只作参考，不用来排除候选：年番在 TMDB 常只记一季
            // （《遮天》60 集、《凡人修仙传》30 集），实际更到 194/205 集，
            // 以前这里会把全部正片排除，只剩下有声书/PS 教程逐条空转。
            if ep == 0 { s -= 8 }
            // 比本地新才有意义；差太多说明是错版本
            if newestLocal > 0, ep > newestLocal {
                let gap = ep - newestLocal
                if gap > gapWindow { s -= 20 }
            }
            if !r.passcode.isEmpty { s += 1 }
            scored.append((r, s, ep))
        }

        // 排序：先「集数最多的排前面」，集数相同再按相关度/质量分。
        // 不在这里截断候选；高失效率资源站里靠后的链接也必须有机会通过本地+AI验证。
        let baseline = max(0, newestLocal)
        scored.sort { a, b in
            let ca = max(a.ep, baseline)
            let cb = max(b.ep, baseline)
            if ca != cb { return ca > cb }
            if a.s != b.s { return a.s > b.s }
            return a.r.url < b.r.url
        }
        return scored.map(\.r)
    }


    /// 在资源站结果里挑「这部剧更新最全的那条分享」：
    /// 只看确实提到这部剧的条目，取标题里集号最大的（集号一样再看画质/相关度）。
    /// 手动「自己选版本」时，搜索页默认高亮的就是这一条。
    @MainActor
    static func fullestShare(candidates: [ResourceSearch.Result],
                             title: String) -> ResourceSearch.Result? {
        let pool = candidates.filter { r in
            guard r.isQuark else { return false }
            let t = normalizeShowFolder(title)
            return Self.relevant(r, target: t) || matches(r.title, target: t) != nil
        }
        let clean = candidates.filter(\.isQuark)
        let list = pool.isEmpty ? clean : pool
        return list.max { a, b in
            let ea = ResourceSearch.Result.maxEpisode(in: a.title)
            let eb = ResourceSearch.Result.maxEpisode(in: b.title)
            if ea != eb { return ea < eb }
            let qa = a.score + (looksLikeFullPack(a.title) ? 1 : 0)
            let qb = b.score + (looksLikeFullPack(b.title) ? 1 : 0)
            return qa < qb
        }
    }

    /// 分享标题里提到的**别的剧名**：`诛仙 最终季 :: 完美世界 动漫 … :: 谷雨街后巷 :: 死灵法师`。
    ///
    /// 用途：这类合集包里，`诛仙 第四季 09.mp4` 是别人的剧，必须丢；
    /// 但 `05.mp4`（只有集号）是这部剧的，必须留。以前只按「文件名里有没有本剧名」判断，
    /// 于是纯集号的文件全被当成「别的剧」扔掉 —— 合集包等于一集都刮不到。
    static func showNameHints(in shareTitle: String, show: String) -> [String] {
        let target = ShareRules.key(show)
        let parts = shareTitle
            .replacingOccurrences(of: "u:", with: " ")
            .components(separatedBy: CharacterSet(charactersIn: "|/\n;；,，:：·【】[]()（）"))
        // 只认「剧名」形态的片段：短、以汉字结尾（`诛仙 最终季`、`死灵法师`），
        // 标签串（`内地 动画 仙侠 冒险`）、句子（`更新至288集`）都不算别的剧，
        // 否则正常文件会被误判成「别人的剧」。
        let noiseWords = ["更新", "集数", "内地", "动画", "仙侠", "冒险", "动漫", "剧集", "电影", "热播",
                          "推荐", "完结", "国语", "中字", "高清", "蓝光", "全集", "汉语", "系列"]
        var out: [String] = []
        for raw in parts {
            var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // 标签串（`内地 动画 仙侠 冒险`）里每个空格分出来的词都不是剧名。
            // 只对**纯标签**这么做：`诛仙 最终季`、`谷雨街后巷 更新05集` 也含短词，
            // 但那是剧名 + 季/更新，不能整段丢掉（以前就这么把「诛仙」漏了）。
            let tagWords = ["内地", "动画", "仙侠", "冒险", "动漫", "剧集", "电影", "热播", "国语",
                            "中字", "高清", "4k", "4K", "蓝光", "双语", "粤语", "日语"]
            let words = p.split(whereSeparator: { $0 == " " || $0 == "　" }).map(String.init)
            if words.count > 1, words.allSatisfy({ tagWords.contains($0) }) { continue }
            p = p.replacingOccurrences(of: #"^(推荐|备选)\s*"#, with: "", options: .regularExpression)
            p = p.replacingOccurrences(of: #"\s*(全\d+集|更新至\d+集|\d+集|第?[一二三四五六七八九十\d]+季|4K|1080p|高清|合集|全套)\s*$"#,
                                       with: "", options: [.regularExpression, .caseInsensitive])
            p = p.trimmingCharacters(in: .whitespacesAndNewlines)
            // 保留空格：`诛仙 最终季` 要拆成「诛仙」+「最终季」，去掉空白就拆不开了
            let cn = String(p.filter { isCJK($0) || $0 == " " })
            guard cn.count >= 2, cn.count <= 14 else { continue }
            // 以「季/部/集/更新」结尾的片段是标签不是剧名；前面只留「剧名本身」
            // 去掉多余的空白后是「一个词 + 季/部」还是「两个词」要分开看：
            //   `诛仙 最终季` → 两个词（剧名 + 季），剧名是「诛仙」
            //   `完美世界 动漫` → 两个词（剧名 + 类型），剧名是「完美世界」
            //   `谷雨街后巷` → 一个词，整串都是剧名
            let ws = cn.split(whereSeparator: { $0 == " " || $0 == "　" }).map(String.init)
            if ws.count > 1 {
                let head = ws[0].replacingOccurrences(of: #"第?[一二三四五六七八九十\d]+[季部]$"#, with: "",
                                                      options: .regularExpression)
                p = head
                // 露头的就是自己这部剧：`完美世界 动漫` 里的「完美世界」不算别的剧
                let hk = ShareRules.key(head)
                if hk.isEmpty || hk == target || target.contains(hk) || hk.contains(target) { continue }
            } else {
                let stripped = String(cn).replacingOccurrences(of: #"(第?[一二三四五六七八九十\d]+[季部])|更新.*$"#,
                                                               with: "", options: .regularExpression)
                p = stripped.isEmpty ? String(cn) : stripped
            }
            let name = String(p.filter { isCJK($0) })
            guard name.count >= 2 else { continue }
            if noiseWords.contains(where: { name.hasPrefix($0) || name == $0 }) { continue }
            // 只保留剧名本身（`诛仙`，不是 `诛仙最终季`）
            let k = ShareRules.key(name)
            guard !k.isEmpty, k != target, !target.contains(k), !k.contains(target) else { continue }
            out.append(name)
        }
        return out
    }

    /// 分类完全按用户选的模式走：选「电影」就按电影规则存，选「剧集」就按剧集规则存。
    /// TMDB 同名条目（如《东京复仇者》既有 tv 又有 movie）只用来取海报/ID，绝不反过来改分类。
    static func verifiedFolder(_ folder: ResourceCenter.MediaFolder,
                               title: String) async -> ResourceCenter.MediaFolder {
        _ = title
        return folder
    }

    /// 这部剧 TMDB 记录的总集数（没有 Key / 查不到时返回 0）。
    static func expectedEpisodes(title: String) async -> Int {
        // 目录名可能是 `完美世界 (2021) {tmdb-124003}`：先直接按里面的 id 取，
        // 再退回用纯剧名搜。以前拿带年份的全名去搜，搜不到就返回 0，集数上限等于没生效。
        let pure = showPureName(title)
        let query = pure.isEmpty ? title : pure
        if !TmdbClient.hasAccess {
            // 没填 TMDB Key：国内动漫走 B 站详情（season_id → total），不需要 Key
            for hit in await AnimePoster.searchAll(keyword: query) {
                guard TransferService.relevant(ResourceSearch.Result(title: hit.title), target: query),
                      hit.seasonId > 0,
                      let d = await AnimePoster.detail(seasonId: hit.seasonId), d.total > 0 else { continue }
                return d.total
            }
            return 0
        }
        if let cached = TmdbClient.shared.cachedBest(query) {
            let n = await episodesOf(id: cached.id, kind: cached.kind)
            if n > 0 { return n }
        }
        guard let best = await TmdbClient.shared.best(query) else { return 0 }
        return await episodesOf(id: best.id, kind: best.kind)
    }

    /// 某一季一共多少集（TMDB `season/N`）；查不到返回 0。
    static func tmdbSeasonEpisodes(title: String, season: Int) async -> Int? {
        guard season > 0 else { return nil }
        let pure = showPureName(title)
        guard let best = await TmdbClient.shared.best(pure.isEmpty ? title : pure), best.kind == "tv" else { return nil }
        let n = await TmdbClient.shared.seasonEpisodeCount(id: best.id, season: season)
        return n > 0 ? n : nil
    }

    /// TMDB 记录的正式季数（查不到返回 0）。只用于核对季号，不用于否决集号。
    static func tmdbSeasonCount(title: String) async -> Int {
        guard TmdbClient.hasAccess else { return 0 }
        let pure = showPureName(title)
        let query = pure.isEmpty ? title : pure
        let best: TmdbItem?
        if let cached = await TmdbClient.shared.cachedBest(query) { best = cached }
        else { best = await TmdbClient.shared.best(query) }
        guard let best, best.kind == "tv" else { return 0 }
        return await TmdbClient.shared.maxSeasonNumber(id: best.id, kind: best.kind)
    }

    /// TMDB 记录的总集数（「全剧一共多少集」）。
    /// 注意：这是**总数**，不是「目前更新到第几集」——
    /// 完美世界 TMDB 说 338 集，腾讯目前只更新到 288 集，两者都对。
    /// 所以它只能用来排除「集号比总数还多」的同名短剧（比如 500 集那种），
    /// 不能用它判断某个分享「超集」就丢掉。
    static func tmdbTotalEpisodes(title: String) async -> Int {
        await expectedEpisodes(title: title)
    }

    private static func episodesOf(id: String, kind: String) async -> Int {
        await TmdbClient.shared.episodeCount(id: id, kind: kind)
    }

    /// 进分享里看一眼：这条分享里到底有多少集、有没有夹带别的剧。
    /// 用来给前端「这条能转存多少集」的提示，也用来判断集号合不合理。
    @MainActor
    static func planShare(_ r: ResourceSearch.Result,
                          target: String,
                          expected: Int,
                          client: QuarkClient) async -> SharePlan {
        var plan = SharePlan()
        guard let parsed = QuarkClient.parseShareURL(r.url) else { return plan }
        guard let stoken = try? await client.shareToken(pwdId: parsed.pwdId, passcode: parsed.passcode),
              let files = try? await client.shareTree(pwdId: parsed.pwdId, stoken: stoken) else {
            plan.compatible = false
            return plan
        }
        plan.total = files.count
        let videos = files.filter { isVideo($0.name) }
        // 用户规则：外层标题是搜索的剧名就够了，里面名字改成什么都要按这部剧算。
        // 所以外层确认时全量视频都算；只有外层都没确认时，才退回内层名匹配做保守判断。
        let mine = videos.filter { matches($0.name, target: target) != nil }
        plan.items = isShareAboutShow(r, show: target) ? videos : (mine.isEmpty ? videos : mine)
        plan.kept = plan.items.count
        plan.maxEpisode = plan.items.compactMap { episodes(in: $0.name).max() }.max() ?? 0
        // 文件名里没有集号的（只有一个「完美世界 4K.mp4」），用标题里的集号兜底
        if plan.maxEpisode == 0 { plan.maxEpisode = maxEpisode(in: r.title) }
        // 集号比 TMDB 记录的总集数还多 → 这不是这部剧（多半是同名短剧/别的剧）
        if expected > 0, plan.maxEpisode > expected + 2 {
            plan.compatible = false
        }
        return plan
    }

    /// 从文件名里抠集号。只认明确的集号写法（`269-4K.mp4`、`S02E05`、`第12集`、`EP05`），
    /// 不会再从 `4K`、`2160p`、`H.265` 里读出一个 4 来。
    static func episodes(in name: String) -> Set<Int> {
        if let ep = EpisodePick.episodeFromName(name) { return [ep] }
        return []
    }

    /// 转存一条搜索结果到指定分类与剧名目录。
    @MainActor
    static func transfer(_ result: ResourceSearch.Result,
                         folder: ResourceCenter.MediaFolder,
                         showTitle: String,
                         center centerParam: ResourceCenter? = nil,
                         skipRange: ClosedRange<Int>? = nil,
                         skipText: String = "",
                         pick: EpisodePick? = nil,
                         manualImport: Bool = false,
                         skipSeason: Int? = nil,
                         partsEnabled: Bool = false,
                         watchedParts: String = "",
                         haveEpisodes: Set<EpKey>? = nil,
                         outerLimit: Int = 0,
                         onlyNewerThan: EpKey? = nil) async -> Outcome {
        let center = centerParam ?? .shared
        guard center.isQuarkConnected else {
            return Outcome(ok: false, message: "还没连接夸克网盘，先在设置里扫码登录")
        }
        guard let parsed = QuarkClient.parseShareURL(result.url) else {
            return Outcome(ok: false, message: "这不是夸克分享链，无法转存：\(result.url.prefix(40))")
        }

        let client = QuarkClient(cookie: center.quarkCookie)
        // 转存前先查容量/权益：32003 的根因通常在这里。
        // 真实案例：Cookie 正常，但会员到期后配额显示 10GB、已用 870GB，
        // 后续 save 任务被夸克拒绝，task 查询只回 capacity limit / unknown task。
        func humanCapacity(_ bytes: Int64) -> String {
            if bytes >= 1024 * 1024 * 1024 {
                return String(format: "%.1fGB", Double(bytes) / 1024 / 1024 / 1024)
            }
            return String(format: "%.0fMB", Double(bytes) / 1024 / 1024)
        }
        if let capacity = try? await client.space(),
           capacity.total > 0, capacity.used >= capacity.total {
            return Outcome(
                ok: false,
                message: "夸克容量/权益超限（Cookie 正常）：已用 \(humanCapacity(capacity.used))，当前配额 \(humanCapacity(capacity.total))。清理网盘或恢复会员后再转存"
            )
        }
        do {
            // 分类目录 → 剧名目录
            let rootId = center.rootFid.isEmpty ? "0" : center.rootFid
            let categoryId = try await client.findOrCreateFolder(name: folder.rawValue, parentId: rootId)
            let showName = normalizeShowFolder(showTitle)
            // 同一部剧只允许一个文件夹：已有就并进去，没有才建（以前会因为它了年份标记而再建一个）
            let showId = try await showFolderId(showName, categoryId: categoryId, client: client).id
            // 资源站外层标题里的篇名也能定季（`东京复仇者三天战争篇` = 第 4 季），
            // 否则分享里的 `12.mp4` 没季号，会被当成 s01e12。
            let arcSeason = ShareRules.seasonHint(fromArcTitle: result.title)
            // 每一部分开：选了「第 N 部/季」就落在 `剧名/s0N/`（第一部直接放剧名目录），
            // 必须先建好子目录，否则分享里的文件会平铺进剧名目录，几部混在一起。
            var partId: String? = nil
            let effectiveSeason = (pick?.season ?? 0) > 0 ? pick!.season : (arcSeason ?? 0)
            if effectiveSeason >= 2 {
                let dirName = String(format: "s%02d", effectiveSeason)
                partId = try await client.findOrCreateFolder(name: dirName, parentId: showId)
            }
            // 不分季（或用户指定了某一季）时默认落在这层；多季的情况下面会给每一季单独建 sNN
            let defaultDest = partId ?? showId

            // 四步链
            let stoken = try await client.shareToken(pwdId: parsed.pwdId, passcode: parsed.passcode)
            let detail = try await client.shareDetail(pwdId: parsed.pwdId, stoken: stoken)
            guard !detail.isEmpty else {
                return Outcome(ok: false, message: "分享内容为空（链接可能已失效）")
            }
            // ===== 拆壳：不管分享里套了几层目录，都只取「文件」这一层 =====
            //
            // 用户网盘里只允许 `剧集/剧名 (年份) {tmdb-id}/文件` 这一种结构。
            // 以前只拆一层，于是 `完丨-丨丨-M丨-S-界（4K）/` 这种壳目录被整包搬进网盘，
            // 里面的 apk / jpg 也跟着进来 —— 这就是「越存越多层」的原因。
            // 拆壳时把「这个文件在第几季的文件夹里」一起记下来：
            // 分享里 `第一季/1.mp4` 和 `第二季/1.mkv` 是一集都叫 1，只能靠文件夹分季。
            let tagged = try await client.shareTreeTagged(pwdId: parsed.pwdId, stoken: stoken, maxDepth: 4)
            let files = tagged.map(\.item)
            // 季号核对：外层标题明确单一季号 + TMDB 正式季数，双重校准内层文件名里的季号。
            // 发布组把 2017 老番按 Crunchyroll 口径拆卷编号（《黑色五叶草第二季》文件写 S06E10/S06E11），
            // 但官方与 TMDB 都只有 2 季，这两集实际是第二季第 10、11 集。
            // 只在出现「可疑的高季号」时才查 TMDB（有缓存），常规分享零额外请求。
            let outerForcedSeason = (pick?.season ?? 0) > 0 ? pick!.season : (arcSeason ?? 0)
            let maxInnerSeason = tagged.compactMap(\.season).max() ?? 0
            let needTmdbSeasonCheck = maxInnerSeason > 0 &&
                (outerForcedSeason == 0 || maxInnerSeason > outerForcedSeason)
            let tmdbMaxSeason = needTmdbSeasonCheck ? await tmdbSeasonCount(title: showTitle) : 0
            if needTmdbSeasonCheck {
                DistLog.write("season-check 《\(showTitle)》 内层最高 S\(maxInnerSeason) 外层季 \(outerForcedSeason) TMDB季 \(tmdbMaxSeason)")
            }
            var seasonFromShare: [String: Int] = [:]
            for t in tagged {
                var s = t.season ?? arcSeason
                if let raw = t.season {
                    if tmdbMaxSeason > 0, raw > tmdbMaxSeason {
                        // TMDB 明确只有 N 季 → 超出的一律是发布组拆卷号，归一到外层季（若合法）或 TMDB 最后一季
                        let target = (outerForcedSeason > 0 && outerForcedSeason <= tmdbMaxSeason)
                            ? outerForcedSeason : tmdbMaxSeason
                        DistLog.write("season-tmdb 《\(showTitle)》 内层 S\(raw) 超过 TMDB \(tmdbMaxSeason) 季 → 归一为第 \(target) 季：\(t.item.name)")
                        s = target
                    } else if outerForcedSeason > 0, raw > outerForcedSeason {
                        DistLog.write("season-override 《\(showTitle)》 内层 S\(raw) 服从外层第 \(outerForcedSeason) 季：\(t.item.name)")
                        s = outerForcedSeason
                    }
                }
                seasonFromShare[t.item.fid] = s
            }
            // 资源站上的**外层标题**（`嫁金钗 30集全集`）才是权威：
            // 分享里面的文件夹名经常被改成不相干的（`b-ba黑夜`）来躲审查，
            // 拿里层名字去比对必然全被当成「别的剧」丢掉 → 用户看到的「一集都没存」。
            let outerOK = isShareAboutShow(result, show: showTitle)
            // 内层名的相似度档位（0 = 完全对不上）。**只用来排序和提示，不否决保存**：
            // 用户定的是「外面搜索出来的名字是准的，里面无论什么都不管直接保存」，
            // 后来补了一句「形近字伪装算这部剧，完全无关的不算」——
            // 所以完全无关的名字（`b-ba黑夜`）不参与打分，但也不拦着保存。
            let innerNames = detail.map(\.name)
            let bestAffinity = innerNames.compactMap { ShareRules.nameAffinity($0, show: showTitle) }.max() ?? 0
            if !outerOK, bestAffinity == 0, !innerNames.isEmpty {
                // 外面也不像、里面也完全对不上：这多半不是这部剧
                if detail.count == 1, let only = detail.first, only.isDir,
                   !ShareRules.isGenericFolderName(only.name) {
                    return Outcome(ok: false,
                                   message: "这条分享里装的是《\(ShareRules.pureName(only.name))》，不是《\(shareTitleForMessage(showTitle))》，已跳过")
                }
            }
            // 只留文件（不要目录）：壳目录一个都不进网盘
            var toSave = files.filter { !$0.isDir }
            guard !toSave.isEmpty else {
                // 空文件夹：分享被清空/已失效，或者里面根本没有视频。绝不建空目录。
                return Outcome(ok: false, message: "这条分享是空的（没有视频文件），已跳过，不会建空文件夹")
            }
            // 只有非视频文件（jpg/apk/txt）也算空：别把这种分享存进来
            let videoCount = toSave.filter { isVideo($0.name) }.count
            guard videoCount > 0 else {
                return Outcome(ok: false, message: "这条分享里没有视频文件（只有图片/安装包），已跳过")
            }
            // ===== 电影只认「一部正片」=====
            //
            // 用户实测：搜电影《小小的我》，分享里其实是 80 个 `1.mp4`…`80.mp4`
            // （每个 6~30MB，共 1.1GB）—— 一整套**微短剧**，外面标题挂着电影名。
            // 以前照单全收，电影目录里就躺了 80 个短剧片段，改名器还把它们当
            // 「同一部片的重复版本」只留最大的一个。
            //
            // 判定：电影分享里如果有**一大堆小文件**（不是 1~2 个大文件的正片/上下集），
            // 就不是电影，一集都不存。正片无论多大都只有 1 个，上下集/CD1CD2 也就 2~4 个。
            if folder == .movie, !manualImport {
                let vids = toSave.filter { isVideo($0.name) }
                let totalBytes = vids.reduce(Int64(0)) { $0 + $1.size }
                let avgMB = vids.isEmpty ? 0 : (totalBytes / Int64(vids.count)) / 1024 / 1024
                // 片段化特征：文件多（> 6）且平均每个都很小（< 120MB）
                let looksLikeClips = vids.count > 6 && avgMB < 120
                if looksLikeClips {
                    return Outcome(ok: false,
                                   message: "这条分享不是电影正片（\(vids.count) 个文件、平均 \(avgMB)MB 一个，像短剧/片段），已跳过")
                }
            }
            // TMDB 总集数仅供参考，不再据此否决整条分享：
            // 年番连续编号（《遮天》194 集 vs TMDB 60 集、《凡人修仙传》205 集 vs TMDB 30 集）
            // 会被误判成「不是这部剧」，导致巡检把所有正片跳过、逐条试几百条无关链接。
            let tmdbTotal = await expectedEpisodes(title: showTitle)
            DistLog.write("tmdb-total 《\(showTitle)》=\(tmdbTotal)（仅参考，不作集数否决） min-video=\(minVideoBytes / 1024 / 1024)MB count=\(toSave.count)")

            // ===== 本地规则（不再让 AI 按内层文件名否决）=====
            // 用户最新规则：外层资源站标题是搜索的剧名就够了；内层名字为了规避夸克审查
            // 改成别的，也一律按搜索剧名算，只按集号走当前改名规则。
            // 因此这里只做确定性校验：视频格式、>=50MB、不是垃圾文件、集号不超 TMDB、不是合集。
            let localVideoCandidates = toSave.filter { it in
                isVideo(it.name) && !isJunkFile(it.name) && !isTooSmall(it.name, size: it.size)
            }
            guard !localVideoCandidates.isEmpty else {
                let sizes = toSave.filter { isVideo($0.name) }
                    .prefix(8)
                    .map { "\($0.name.prefix(28))=\($0.size / 1024 / 1024)MB" }
                    .joined(separator: ", ")
                DistLog.write("no-video-candidates 《\(showTitle)》 videos=\(videoCount) sizes=\(sizes)")
                return Outcome(ok: false, message: "这条分享没有符合本地规则的视频（需可播放且至少 50MB），整条跳过换下一条")
            }

            // AI 语义判定以前会用内层文件名把「名字被改掉的正片」判成别的剧，
            // 和用户现在定的规则冲突。这里保留开关读取只为写日志：判定结果不再参与过滤。
            let aiEnabled = !manualImport && SemanticJudge.Config.load() != nil
            if aiEnabled {
                DistLog.write("semantic-judge: 《\(showTitle)》按“外层标题为准、内层名字不过滤”规则，跳过 AI 文件名判定")
            }

            let rules = ShareRules.filter(pick: pick,
                                          maxEpisode: tmdbTotal,
                                          trustOuterTitle: outerOK && !result.isMegaPack)
            let totalBefore = toSave.filter { !$0.isDir }.count
            // 外层标题确认即视为这部剧：内层名字、AI 判定都不再否决。
            let outerConfirmed = outerOK && !result.isMegaPack
            toSave = toSave.filter { it in
                if it.isDir || !isVideo(it.name) { return false }
                // 增量更新（用户规则）：网盘里已存到第 N 集，就只补比 N 更新的集；
                // 网盘缺的中间集（例如没有 1–4）一律不补。按「季+集」比较，避免第二季第 1 集被第一季挡掉。
                // 电影没有集号概念，不走这条。
                if let onlyNewerThan, folder != .movie {
                    guard let ep = ShareRules.episode(from: it.name) else { return false }
                    let s = max(1, seasonFromShare[it.fid] ?? ShareRules.season(from: it.name))
                    guard EpKey(season: s, episode: ep) > onlyNewerThan else { return false }
                }
                if isJunkFile(it.name) { return false }
                if !manualImport, isTooSmall(it.name, size: it.size) { return false }
                if manualImport {
                    // 手动链接：文件名不参与"是不是这部剧"的否决，但**用户自己选的保存方式必须生效**
                    // （以前直接 return true，于是「只存这几集 / 从第几集起 / 某个区间」全没用）
                    let epM = ShareRules.episode(from: it.name)
                    let seasonM = max(1, ShareRules.season(from: it.name))
                    if folder == .movie {
                        let part = epM ?? 1
                        if let pick, !pick.wantsAll, !pick.contains(part) { return false }
                        if partsEnabled, ResourceCenter.Watch.parseParts(watchedParts).contains(part) { return false }
                        if let haveEpisodes, haveEpisodes.contains(EpKey(season: 1, episode: part)) { return false }
                        return true
                    }
                    if let pick, !pick.wantsAll {
                        if pick.season > 0, pick.season != seasonM { return false }
                        guard let epM, pick.contains(epM) else { return false }
                    }
                    if let epM, let skipRange {
                        // 填了季号就只跳过该季；没填就按集号在整个剧里算
                        let seasonMatches = (skipSeason ?? 0) == 0 || skipSeason == seasonM
                        if seasonMatches, skipRange.contains(epM) { return false }
                    }
                    // 「更新」：目录里已经有的（季 + 集）不再存。
                    // 以前只比集号，第二季第 1 集会被第一季第 1 集挡掉。
                    if let epM, let haveEpisodes,
                       haveEpisodes.contains(EpKey(season: max(1, seasonFromShare[it.fid] ?? seasonM),
                                                   episode: epM)) { return false }
                    return true
                }
                // ===== 外层标题写了「更 N 集」→ 只收 1…N，超号/无集号一律不收 =====
                // 用户实测：外面写「更11集」，分享包里却塞了「剧场版 56 份」+「第一季 165–170」
                // +「Season 2 - 171…179（全系列连续编号）」，全被当成第二季收进来，变成 614 个文件。
                // 外层标题是权威：它说 11 集，就只认 1–11 集。
                //  - 能识别集号且 1…N → 收
                //  - 识别不出集号（剧场版/特别篇/无集号）→ 不收
                //  - 集号 > N（第一季集数、全系列编号）→ 不收
                // 只对「外层明确写了集数」(outerLimit>0) 且非电影、非手动导入生效；
                // 标题没写集数时不拦，避免误伤。
                if outerLimit > 0, folder != .movie {
                    guard let ep = ShareRules.episode(from: it.name), ep >= 1, ep <= outerLimit else {
                        return false
                    }
                }
                if !hasEvidence(it.name, show: showTitle, outerConfirmed: outerConfirmed) { return false }
                let pureCN = String(showPureName(showTitle).filter { isCJK($0) })
                let otherShows = showNameHints(in: result.title, show: showTitle)
                if !outerOK, !belongsToShow(it.name, pureName: pureCN, otherShows: otherShows) { return false }
                return rules.accepts(it.name, show: showTitle)
            }
            // 同一集有多份：只存**文件最大**的那份（用户最新规则：「去重，保存文件最大的一个」）。
            // 体积相同才用中文名做并列裁决。以前是中文名优先、哪怕它小一点，已按用户要求改。
            //
            // 关键：键是「季 + 集」，不是只有集号。分享里同时有第一季 1–16 集和第二季第 1 集时，
            // 第二季第 1 集以前会被当成「第一季第 1 集已经有一份」而丢掉（用户实测少了一集）。
            var byEpisode: [EpKey: QuarkItem] = [:]
            var keepList: [QuarkItem] = []
            func hasHan(_ s: String) -> Bool {
                s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
            }
            func better(_ a: QuarkItem, than b: QuarkItem) -> Bool {
                if a.size != b.size { return a.size > b.size }
                return hasHan(a.name) && !hasHan(b.name)
            }
            for it in toSave {
                let hint = (pick?.season ?? 0) > 0 ? pick?.season : seasonFromShare[it.fid]
                guard let key = EpKey.from(fileName: it.name, folderSeason: hint)
                    else { keepList.append(it); continue }
                if let prev = byEpisode[key] {
                    if better(it, than: prev) { byEpisode[key] = it }
                } else {
                    byEpisode[key] = it
                }
            }
            keepList += byEpisode.keys.sorted().compactMap { byEpisode[$0] }
            toSave = keepList
            // 筛完是空的 → 这条分享没有你要的东西，**什么都不存**，直接换下一条
            if toSave.isEmpty {
                let what = pick.map(\.summary) ?? "这部剧的"
                return Outcome(ok: false,
                               message: "这条分享里没有 \(what)（分享里只有别的剧号/别的文件），一集都没存")
            }
            let keptCount = toSave.filter { !$0.isDir }.count
            // ===== 分季落位 =====
            // 同一部剧的第一季 / 第二季各回各的 s01 / s02，一次分好；
            // 也不再因为「集号相同」互相覆盖（第一季第 1 集 ≠ 第二季第 1 集）。
            var destOfFile: [String: String] = [:]      // 文件 fid → 落点目录 fid
            var dests: [String] = []                    // 这次要用到的落点目录
            var destSeason: [String: Int] = [:]         // 落点目录对应的季（0 = 不分季）
            if folder == .movie {
                dests = [defaultDest]
                destSeason[defaultDest] = 0
                for it in toSave { destOfFile[it.fid] = defaultDest }
            } else {
                var seasonOfFile: [String: Int] = [:]
                for it in toSave {
                    let s: Int
                    if (pick?.season ?? 0) > 0 { s = pick!.season }
                    else if let hint = seasonFromShare[it.fid] { s = hint }
                    else { s = max(1, ShareRules.season(from: it.name)) }
                    seasonOfFile[it.fid] = s
                }
                let seasonSet = Set(seasonOfFile.values)
                if seasonSet.count > 1, partId == nil {
                    // 分享里有多季：每一季建自己的 sNN（已存在就复用）
                    for s in seasonSet.sorted() {
                        let dirName = String(format: "s%02d", s)
                        let id = try await client.findOrCreateFolder(name: dirName, parentId: showId)
                        if !dests.contains(id) { dests.append(id) }
                        destSeason[id] = s
                    }
                    for it in toSave {
                        let s = seasonOfFile[it.fid] ?? 1
                        if let id = dests.first(where: { destSeason[$0] == s }) { destOfFile[it.fid] = id }
                    }
                } else {
                    dests = [defaultDest]
                    destSeason[defaultDest] = partId != nil ? (pick?.season ?? 0)
                                              : (seasonSet.count == 1 ? (seasonSet.first ?? 0) : 0)
                    for it in toSave { destOfFile[it.fid] = defaultDest }
                }
            }
            // 转存前每个落点里已经有哪些「季 + 集」
            var beforeKeys: [String: Set<EpKey>] = [:]
            for dest in dests {
                beforeKeys[dest] = await existingEpisodes(client: client, directoryId: dest,
                                                          season: destSeason[dest] ?? 0)
            }
            // 每个落点各发一次转存任务
            for dest in dests {
                let group = toSave.filter { (destOfFile[$0.fid] ?? defaultDest) == dest }
                guard !group.isEmpty else { continue }
                let taskId = try await client.saveShare(pwdId: parsed.pwdId, stoken: stoken, items: group, to: dest)
                let done = try await client.pollTask(taskId)
                guard done else {
                    return Outcome(ok: false, message: "转存任务没有在预期时间内完成，稍后到网盘确认")
                }
            }

            let filteredNote = totalBefore > keptCount ? "（分享里 \(totalBefore) 个文件，只存了属于这部剧的 \(keptCount) 个）" : ""
            // 回读每个落点：现在有哪些「季 + 集」、这次真正新落盘的是哪些
            var allKeys: [EpKey] = []
            var newKeys: [EpKey] = []
            var newFiles: [String] = []
            for dest in dests {
                let files = await collectFiles(client: client, directoryId: dest,
                                               season: destSeason[dest] ?? 0)
                let before = beforeKeys[dest] ?? []
                for f in files {
                    guard let key = f.key else { continue }
                    allKeys.append(key)
                    if !before.contains(key) {
                        newKeys.append(key)
                        newFiles.append(f.name)
                    }
                }
            }
            allKeys = Array(Set(allKeys)).sorted()
            newKeys = Array(Set(newKeys)).sorted()
            newFiles = Array(Set(newFiles)).sorted()

            // 诊断日志：回读后目录里共几集、转存前几集、这次新增几集。
            // 用户遇到「网盘已有这部剧、一直转存但没变化」时，这条能直接看出是不是全被判成「已有集」。
            let beforeTotal = beforeKeys.values.reduce(Set<EpKey>()) { $0.union($1) }.count
            DistLog.write("readback 《\(showTitle)》 目录现有 \(allKeys.count) 集 / 转存前 \(beforeTotal) 集 / 本次新增 \(newKeys.count) 集 \(newFiles.prefix(6).joined(separator: ","))")
            if newKeys.isEmpty && newFiles.isEmpty {
                // 可能分享本身就在夸克里已经有同名目录，夸克会合并；也算成功
                var res = Outcome(ok: true,
                                  message: "已转存到 \(folder.rawValue)/\(showName)\(filteredNote)（夸克提示无新增文件）",
                                  targetFid: showId)
                res.allEpisodes = Array(Set(allKeys.map(\.episode))).sorted()
                res.allKeys = allKeys
                res.organizedAs = showName
                return res
            }

            var where_ = "\(folder.rawValue)/\(showName)"
            if folder != .movie, dests.count > 1 {
                let parts = dests.compactMap { destSeason[$0] }.filter { $0 > 0 }.sorted()
                    .map { String(format: "s%02d", $0) }
                if !parts.isEmpty { where_ += "（\(parts.joined(separator: "、"))）" }
            }
            var msg = "已转存 \(newFiles.count) 个文件到 \(where_)\(filteredNote)"
            if folder == .movie {
                msg += "；新增 \(newFiles.count) 个文件"
            } else if !newKeys.isEmpty {
                let bySeason = Dictionary(grouping: newKeys, by: \.season)
                if bySeason.count > 1 {
                    let parts = bySeason.keys.sorted().map { s in
                        "第 \(s) 季 \(bySeason[s]!.count) 集"
                    }
                    msg += "；新增 \(newKeys.count) 集（\(parts.joined(separator: "，"))）"
                } else {
                    msg += "；新增 \(newKeys.count) 集（第 \(compactList(newKeys.map(\.episode))) 集）"
                }
            }
            var res = Outcome(ok: true, message: msg, targetFid: showId)
            res.addedFiles = newFiles
            res.addedKeys = newKeys
            res.addedEpisodes = Array(Set(newKeys.map(\.episode))).sorted()
            res.allKeys = allKeys
            res.allEpisodes = Array(Set(allKeys.map(\.episode))).sorted()
            res.organizedAs = showName
            return res
        } catch let e as QuarkAuthError {
            DistLog.write("transfer-exit 夸克登录失效：\(e.message)")
            return Outcome(ok: false, message: e.message)
        } catch {
            let msg = error.localizedDescription
            // 夸克判定「文件涉及违规内容」（code 41010 / 41013 这类）：
            // 这条分享已经被平台封了，**重试永远失败**。
            // 用户的要求：「遇到违规先把那条链接拉黑，自动换别的」。
            // 以前这里只当普通错误重试，一条违规链接就能把整个追更卡死 20 多轮
            // （仙逆就是这么卡住的：34 条链接全试完，每轮都撞 41010）。
            // 41010 违规内容 / 41011 地址已失效 / 41012 好友已取消分享 / 41013 提取码错误
            // —— 这四种都是**这条链接永久作废**，重试一亿次也一样。
            if msg.contains("41010") || msg.contains("41011") || msg.contains("41012")
                || msg.contains("41013") || msg.contains("违规")
                || msg.contains("已失效") || msg.contains("已取消") {
                return Outcome(ok: false,
                               message: "分享已作废（失效/取消/违规封禁），这条链接拉黑，换下一条")
            }
            return Outcome(ok: false, message: msg)
        }
    }

    // MARK: - 智能补集

    /// 把「资源站搜到的分享」挑出最适合补到本地的那一条。
    ///
    /// - 只看夸克（别的网盘不能转存）
    /// - 一个分享装十部剧的合集包排最后（会夹带无关内容）
    /// - 用本地已有集号判断：差得太多说明是错版本，只留最近的 gapWindow 集
    /// - 标题不像这部剧的（例如搜「三体」全是小说）直接跳过
    @MainActor
    static func pickBest(candidates: [ResourceSearch.Result],
                         title: String,
                         haveEpisodes: Set<Int>,
                         alreadySaved: Set<String>,
                         policy: EpisodePolicy = .all) async -> ResourceSearch.Result? {
        let ordered = await ranked(candidates: candidates,
                                   title: title,
                                   haveEpisodes: haveEpisodes,
                                   alreadySaved: alreadySaved,
                                   policy: policy)
        return ordered.first
    }

    /// 标题里挂了不止一部剧：`#完美世界…#诛仙…#狐妖小红娘`
    static func isMultiShowBundle(_ title: String) -> Bool {
        let shows = title.components(separatedBy: "#")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return shows.count >= 2
    }

    /// 合集包：**用户明确不要**（说过很多次）。
    ///
    /// 判据：
    ///   1. 标题里挂着别的剧名（多剧打包）
    ///   2. 标题写着「合集 / 全集 / 全 XX 集 / 完结打包」
    ///   3. 标题里有好几个「更新至 X 集」（一条分享塞了好几部剧）
    static func isBundlePack(_ title: String) -> Bool {
        if isMultiShowBundle(title) { return true }
        let t = title
        for key in ["合集", "打包", "全本"] where t.contains(key) { return true }
        // 注意：`全08集`（一整季）不是合集包，那是正常的整季分享，要留。
        // 只有「多部/多剧」意义上的才算：`合集`、`全N季`、`1-3部合集`、`多剧`
        if let re = try? NSRegularExpression(pattern: #"(全\s*\d{1,2}\s*季|\d+\s*[-~]\s*\d+\s*部)"#),
           re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil { return true }
        // 一条标题里写着好几部剧各自的进度（`…A 更新至8集：B 更新至3集：C 更新至5集`）
        let updates = t.components(separatedBy: "更新至").count - 1
        if updates >= 2 { return true }
        // 一部片的文件名里不会出现这么多分隔的「剧名 (年份)」；多部剧打包才会
        if let re = try? NSRegularExpression(pattern: #"[\u4e00-\u9fa5]{2,}\s*\(\s*(19|20)\d{2}\s*\)"#),
           re.numberOfMatches(in: t, options: [], range: NSRange(t.startIndex..., in: t)) >= 2 {
            return true
        }
        return false
    }

    /// 标题像不像「整部剧打包」：`更新至288集「合集」`、`全40集`。
    static func looksLikeFullPack(_ title: String) -> Bool {
        if title.contains("合集") || title.contains("全集") || title.contains("全本") { return true }
        if let re = try? NSRegularExpression(pattern: #"全\s*\d{1,4}\s*[集话]|\d{1,4}\s*集全"#),
           re.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil {
            return true
        }
        return false
    }

    /// 「这条分享本身是不是在说这部剧」——**只看资源站外面的标题**（好搜库的 `note`）。
    ///
    /// 为什么必须只看外面：分享者为了躲审查/防封，会把夸克分享里的文件夹改成
    /// 跟剧名毫无关系的名字（用户实测：搜「嫁金钗」，分享里是 `b-ba黑夜`）。
    /// 拿里层名字去比，一定会被当成「别的剧」把整条拒掉 —— 手动点保存就变成「一集都没存」。
    ///
    /// 所以外面标题对得上 = 这条分享就是这部剧，里面叫什么都照存，
    /// 最终落在 `剧集/嫁金钗 (2026)/` 下，不用里层的乱名。
    static func isShareAboutShow(_ r: ResourceSearch.Result, show: String) -> Bool {
        let name = showPureName(show)
        guard !name.isEmpty else { return true }
        // 1. 标题里写着这部剧（中文 / 中英混写 / 打散写法都算）
        if relevant(r, target: name) { return true }
        if matches(r.title, target: name) != nil { return true }
        let wantKey = ShareRules.key(name)
        guard wantKey.count >= 2 else { return true }
        let titleKey = ShareRules.key(normalizeTitle(r.title))
        // ===== 「标题里含剧名」必须配字数限制，否则会误判 =====
        //
        // 真实事故（用户追踪「仙逆」，目录里冒出真人剧）：
        //   标题 `修仙逆袭记（79集）` → key() 去掉符号变成 `修仙逆袭记79集`
        //   里面**包含** `仙逆` → 旧逻辑直接判「这是《仙逆》的分享」❌
        //
        // 用户的原话：「就算是混搭的，也不能超过原剧名的字数」。
        let wantCN = String(wantKey.filter { isCJK($0) })
        let allCN = String(r.title.filter { isCJK($0) })
        if titleKey.contains(wantKey) {
            guard let hit = titleKey.range(of: wantKey) else { return false }
            // 剧名**前面**多出来的汉字（`修仙` 的「修」）：不能超过剧名一半
            let prefixCN = String(titleKey[titleKey.startIndex..<hit.lowerBound].filter { isCJK($0) })
            // 剧名**后面**多出来的汉字（`袭记`）：不能超过剧名 + 2
            let suffixCN = String(titleKey[hit.upperBound...].filter { isCJK($0) })
            if prefixCN.count <= max(1, wantCN.count / 2), suffixCN.count <= wantCN.count + 2 {
                return true
            }
            // 标题整体就很短（裸剧名 / 剧名+画质）：也算
            if allCN.count <= wantCN.count + 2 { return true }
            return false
        }
        return false
    }

    /// 标题是否在说这部剧。
    ///
    /// 资源站的标题五花八门：
    ///   `完美世界 第六季 4K 更新至280集`       → 完整中文，直接命中
    ///   `【完美世界】更新至第288集「合集」`      → 完整中文
    ///   `完 美 世 界`                          → 去空格后命中
    ///   `wm世界`                               → 中英混写，拼音首字母 + 中文
    ///   `wmsj_4k_更新至280集`                   → 纯拼音首字母
    /// 三种都要认，否则追更时会漏掉一大半分享。
    static func relevant(_ r: ResourceSearch.Result, target: String) -> Bool {
        matches(r.title, target: target) != nil
    }

    /// 命中强度：数字越大越可信，nil 表示不像这部剧。
    ///   3 = 完整中文标题
    ///   2 = 中文去空格/去季部后命中
    ///   1 = 拼音首字母（纯缩写或中英混写）
    /// 排序时用它把「中文完整标题」排在「wmsj 这种缩写」前面。
    static func matchStrength(_ title: String, target: String) -> Int? {
        matches(title, target: target)
    }

    /// 标题里这首不是这部剧。
    ///
    /// 用户定的规矩（原话）：「只识别分享链接是 中文 / 英文加中文 / 中间有符号 / 中英文混合的，
    /// 别整合到一起」。也就是**只认标题里真写了剧名**的分享：
    ///   `完美世界 289集`          → 命中（中文）
    ///   `【完美世界】更新至288集`   → 命中（中间有符号）
    ///   `Perfect World 完美世界 289` → 命中（英文+中文）
    ///   `wm世界`、`wmsj_4k`        → **不算**（纯拼音缩写），以前就是它们把别的剧混进来
    ///
    /// 返回 nil = 不是这部剧。
    /// 标题/剧名匹配缓存：搜索页排序、列表过滤、转存排队都会反复调 matches，
    /// 每次都构造正则 + 遍历字符。缓存命中后是 O(1)，是「点一下就卡」的关键修复。
    private static let matchCache: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 8000
        return c
    }()

    static func matches(_ title: String, target: String) -> Int? {
        let key = "\(target)\u{1}\(title)" as NSString
        if let hit = matchCache.object(forKey: key) {
            let v = hit.intValue
            return v == 0 ? nil : v
        }
        let result = computeMatch(title, target: target)
        matchCache.setObject(NSNumber(value: result ?? 0), forKey: key)
        return result
    }

    private static func computeMatch(_ title: String, target: String) -> Int? {
        // 剧名去掉季/部：`完美世界 第六季 (2025)` 也要能匹配只写「完美世界」的分享
        let cleanTarget = normalizeShowFolder(target)
            .replacingOccurrences(of: #"(第.{1,3}[季部]|Season\s*\d+)"#, with: "", options: .regularExpression)
        let ct = compact(cleanTarget)
        guard !ct.isEmpty else { return 3 }
        let targetCN = String(ct.filter { isCJK($0) })

        let t = normalizeTitle(title)
        let tc = compact(t)

        // 0. 标题里挂着好几部剧（`#完美世界…#诛仙…#狐妖小红娘`）时，别被「别的剧名」带跑：
        //    资源站就是靠堆关键词让人搜到，真正的判据是分享里的文件夹名
        //    （见 transfer() 里的 ShareRules.folderIsShow）。
        //    这里只做一件事：第一个 # 后面的那段剧名对得上，就算命中。

        // 1. 标题里有完整剧名（中文 / 英文+中文 / 中间带符号，都是这一条）
        //    **但要挡住「名字里只是碰巧包含剧名」**：
        //    `修仙逆袭记（79集）` 的 compact 是 `修仙逆袭记79集`，contains `仙逆` 成立，
        //    可它是另一部**真人剧**（用户真实遇到的事故）。
        //    判据：剧名前后多出来的汉字不能太多 —— 前面 ≤ 剧名一半，后面 ≤ 剧名+2。
        if tc.contains(ct) {
            if let hit = tc.range(of: ct) {
                // 剧名**前面**的字（`修仙逆袭记` 里的「修」）：超过剧名一半就说明是另一部
                let prefixCN = String(tc[tc.startIndex..<hit.lowerBound].filter { isCJK($0) })
                if prefixCN.count > max(1, targetCN.count / 2) { return nil }
                // 剧名**后面**的字：大多是「更新至N集/国漫/年番/4K中字」这类描述，正常。
                // 只有「后面紧跟着一长串汉字且不含任何描述词」才可能是另一部剧名。
                let suffixText = String(tc[hit.upperBound...])
                let suffixCN = String(suffixText.filter { isCJK($0) })
                // 阈值收紧：剧名后面**仅次于剧名本身长度**的汉字都算可疑。
                // `仙逆`(2) → 后缀超过 2 个字就要看是不是描述词。
                // `修仙逆袭记（79集）` 的后缀是 `袭记集`(3 字)，超过 2 → 进入检查；
                // 里面没有「更新/全集/年番」这类成词描述 → 判定为另一部剧名，拒绝。
                // `完美世界 更新至289集` 的后缀 `更新至集` 含「更新至」→ 判定为描述，放行。
                if !suffixCN.isEmpty, suffixCN.count > targetCN.count {
                    // 「描述词」必须是**成词**的，不能只认单个「集」字 ——
                    // `修仙逆袭记（79集）` 的剩余部分是 `袭记集`，含一个「集」字，
                    // 把单字当描述词就会放行这部真人剧（用户真实踩到的坑）。
                    let noiseWords = ["更新至", "更新到", "更新", "更至", "全集", "完结", "年番",
                                      "国漫", "动漫", "动画", "剧集", "电影", "国语", "中字",
                                      "双语", "高清", "蓝光", "画质", "码率", "合集", "抢先"]
                    let isDescription = noiseWords.contains { suffixCN.contains($0) }
                    if !isDescription { return nil }
                }
                return 3
            }
            return 3
        }

        // 2. 去掉字母数字和标点再比一次（`【完美世界】`、`完美世界(2021)`、`完 美 世 界`）
        if targetCN.count >= 2, tc.contains(targetCN) {
            if let hit = tc.range(of: targetCN) {
                let prefixCN = String(tc[tc.startIndex..<hit.lowerBound].filter { isCJK($0) })
                let suffixCN = String(tc[hit.upperBound...].filter { isCJK($0) })
                if prefixCN.count <= max(1, targetCN.count / 2),
                   suffixCN.count <= targetCN.count + 2 {
                    return 3
                }
            } else {
                return 3
            }
        }

        // 3. 中英文混合：`Perfect World 完美世界` 里的剧名被词分开时，
        //    要求至少 2 个连续汉字都在标题里（上面已经拦过了），这里只额外允许
        //    「剧名 中间夹了英文」的情况：`完美Perfect世界`
        if targetCN.count >= 3 {
            var re = ""
            for ch in targetCN.dropLast() {
                re += NSRegularExpression.escapedPattern(for: String(ch)) + "[a-z0-9]*"
            }
            re += NSRegularExpression.escapedPattern(for: String(targetCN.last!))
            if let rx = try? NSRegularExpression(pattern: re, options: [.caseInsensitive]),
               rx.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil {
                return 2
            }
        }
        return nil
    }

    /// 剧名的拼音首字母：完美世界 → wmsj
    /// 用系统自带的中文转拼音（CFStringTransform），不需要额外装库。
    static func pinyinInitials(_ s: String) -> String {
        let cn = String(s.filter { isCJK($0) })
        guard !cn.isEmpty else {
            return s.lowercased().filter { $0.isLetter }
        }
        let mutable = NSMutableString(string: cn) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        // "wan mei shi jie" → "wmsj"
        let words = (mutable as String).split(separator: " ")
        return words.compactMap { $0.first }.map { String($0).lowercased() }.joined()
    }

    /// 标题清洗：全角转半角、去掉画质/年份/站点前缀这些干扰，只留能比对的字。
    static func normalizeTitle(_ s: String) -> String {
        var t = s.precomposedStringWithCanonicalMapping
        t = t.replacingOccurrences(of: "【", with: "[")
             .replacingOccurrences(of: "】", with: "]")
             .replacingOccurrences(of: "（", with: "(")
             .replacingOccurrences(of: "）", with: ")")
             .replacingOccurrences(of: "《", with: "")
             .replacingOccurrences(of: "》", with: "")
        return t.lowercased()
    }

    /// 只留中文和字母数字：`【完美世界】4K 更新至280集` → `完美世界4k更新至280集`
    static func compact(_ s: String) -> String {
        String(s.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    static func isCJK(_ ch: Character) -> Bool {
        guard let v = ch.unicodeScalars.first?.value else { return false }
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v)
    }

    static func maxEpisode(in title: String) -> Int {
        ResourceSearch.Result.maxEpisode(in: title)
    }

    // MARK: - 转存

    /// 剧名目录名：`遮天 (2023) {tmdb-224839}` → `遮天 (2023)`
    /// 保留年份方便 TMDB 识别，去掉 tmdb 标记让目录干净。
    static func normalizeShowFolder(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = s.range(of: #"\s*\{tmdb-?\d+\}"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        if let r = s.range(of: #"\s*\{[^}]*\}"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        s = s.replacingOccurrences(of: "／", with: "/")
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 在指定目录下递归找视频文件（用于巡检判断有没有新集）。
    /// 目录里现有的「季 + 集」。季/部子目录算进去，子目录名里的季优先。
    static func existingEpisodes(client: QuarkClient, directoryId: String, season: Int) async -> Set<EpKey> {
        Set((await collectFiles(client: client, directoryId: directoryId, season: season)).compactMap(\.key))
    }

    /// 目录里每个视频的名字 + (季, 集)。season > 0 表示这一层已知是第几季。
    static func collectFiles(client: QuarkClient, directoryId: String, season: Int,
                             depth: Int = 0) async -> [(name: String, key: EpKey?)] {
        guard depth < 4 else { return [] }
        guard let items = try? await client.listItems(directoryId: directoryId, size: 100) else { return [] }
        var out: [(name: String, key: EpKey?)] = []
        for item in items {
            if item.isDir {
                let sub = ManualOrganize.folderSeason(item.name) ?? (season > 0 ? season : nil)
                out += await collectFiles(client: client, directoryId: item.fid,
                                          season: sub ?? 0, depth: depth + 1)
            } else {
                let known = season > 0 ? season : nil
                out.append((item.name, EpKey.from(fileName: item.name, folderSeason: known)))
            }
        }
        return out
    }

    static func listVideos(client: QuarkClient, directoryId: String, depth: Int = 0) async -> [QuarkItem] {
        guard depth < 4 else { return [] }
        guard let items = try? await client.listItems(directoryId: directoryId, size: 100) else { return [] }
        var out: [QuarkItem] = []
        for item in items {
            if item.isDir {
                out += await listVideos(client: client, directoryId: item.fid, depth: depth + 1)
            } else if isVideo(item.name) {
                out.append(item)
            }
        }
        return out
    }

    static func isVideo(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["mp4", "mkv", "avi", "mov", "m4v", "ts", "webm", "wmv", "flv", "m2ts"].contains(ext)
    }
}
