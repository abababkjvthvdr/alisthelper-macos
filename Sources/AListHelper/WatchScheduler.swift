import Foundation

/// 追更巡检：定时去资源站搜新集，发现比上次新的就转存，并推送通知。
@MainActor
final class WatchScheduler: ObservableObject {
    static let shared = WatchScheduler()

    private let defaults = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
    private var timer: Timer?
    private var busy = false

    /// 是否启用定时巡检。
    @Published var enabled: Bool = false {
        didSet {
            defaults.set(enabled, forKey: Keys.enabled)
            // 关掉巡检之后，定时改名也不该再单独跑（改名已经并进巡检里了）
            defaults.set(enabled && !renameTogether, forKey: Keys.renamePaused)
            reschedule()
        }
    }

    /// 手动链接优先：先查用户保存的分享，失效/没新集就自动全局搜索兜底。
    /// 2026-12-22 用户新要求：「分享不分享了，巡检要自动全局搜索保存最新的」。
    /// 沿用老 key（rc.watch.manualOnly），老配置不用改：
    ///   开着 = 手动链接优先，失效/不再更新时自动搜全网换链；
    ///   关着 = 每次都直接全局搜索。
    @Published var manualOnly: Bool = true {
        didSet { defaults.set(manualOnly, forKey: Keys.manualOnly) }
    }

    /// 定时改名是否并入巡检（默认开）。关掉就恢复成原来独立的时间点。
    @Published var renameTogether: Bool = true {
        didSet {
            defaults.set(renameTogether, forKey: Keys.renameTogether)
            defaults.set(enabled && !renameTogether, forKey: Keys.renamePaused)
        }
    }

    /// 巡检间隔（小时）。
    @Published var intervalHours: Int = 6 {
        didSet {
            defaults.set(intervalHours, forKey: Keys.interval)
            reschedule()
        }
    }

    /// 每天巡检的时间点（小时:分钟），不限制个数。
    /// 以前是「每 N 小时」的间隔式，用户要的是像 Mediary Scout 那样
    /// 可以自己排几个固定时间点，所以换成时间表。
    @Published var dailyTimes: [TimeOfDay] = TimeOfDay.defaults {
        didSet {
            defaults.set(dailyTimes.map { $0.text }, forKey: Keys.times)
            reschedule()
        }
    }

    /// 时间点：`08:00`
    struct TimeOfDay: Hashable, Identifiable, Comparable {
        var hour: Int
        var minute: Int
        var id: String { text }
        var text: String { String(format: "%02d:%02d", hour, minute) }
        var minutes: Int { hour * 60 + minute }

        static func < (a: TimeOfDay, b: TimeOfDay) -> Bool { a.minutes < b.minutes }

        /// `"08:30"` → TimeOfDay
        init?(text: String) {
            let parts = text.split(separator: ":")
            guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]),
                  (0...23).contains(h), (0...59).contains(m) else { return nil }
            self.hour = h
            self.minute = m
        }
        init(hour: Int, minute: Int) {
            self.hour = hour
            self.minute = minute
        }
        static var defaults: [TimeOfDay] { [TimeOfDay(hour: 10, minute: 0), TimeOfDay(hour: 20, minute: 0)] }
    }

    private var lastRunAt: Date {
        get { defaults.object(forKey: Keys.lastRun) as? Date ?? .distantPast }
        set { defaults.set(newValue, forKey: Keys.lastRun) }
    }

    init() {
        enabled = defaults.bool(forKey: Keys.enabled)
        renameTogether = defaults.object(forKey: Keys.renameTogether) as? Bool ?? true
        manualOnly = defaults.object(forKey: Keys.manualOnly) as? Bool ?? true
        let saved = defaults.integer(forKey: Keys.interval)
        if saved > 0 { intervalHours = saved }
        if let texts = defaults.stringArray(forKey: Keys.times) {
            let parsed = texts.compactMap(TimeOfDay.init(text:))
            if !parsed.isEmpty { dailyTimes = parsed.sorted() }
        }
        // 巡检开着、又选了「巡检时一起改名」，就不再让独立定时改名跑
        defaults.set(enabled && !renameTogether, forKey: Keys.renamePaused)
        reschedule()
    }

    /// App 启动时调用：只在用户真的开过巡检时才重设定时器。
    /// 以前是 init 里无条件 reschedule，结果只要开关是开的、
    /// 不管从哪条路径创建了这个单例，巡检都会悄悄跑起来。
    func startIfEnabled() {
        reschedule()
        if enabled, lastRunAt != .distantPast {
            // 后台跑着的时候可能错过了时间点，启动后补一次
            let due = Date().timeIntervalSince(lastRunAt) >= TimeInterval(max(1, intervalHours) * 3600)
            if due {
                Task { @MainActor in
                    // 刚开机网还没起来时搜资源站会全军覆没，等 90 秒再补跑
                    try? await Task.sleep(nanoseconds: 90_000_000_000)
                    _ = await checkAll()
                }
            }
        }
    }

    /// 界面上显示的「上次巡检」。
    var lastRunText: String? {
        guard lastRunAt != .distantPast else { return nil }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return "上次巡检 " + f.string(from: lastRunAt)
    }

    /// 下一次该跑的时间。「上次巡检」画面用。
    var nextRunText: String? {
        guard enabled, let next = nextFireDate() else { return nil }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return "下次 " + f.string(from: next)
    }

    /// 算下一次巡检时间（按每天的时间表，不限制几点几个）。
    private func nextFireDate(from now: Date = Date()) -> Date? {
        guard enabled, !dailyTimes.isEmpty else { return nil }
        let cal = Calendar.current
        var best: Date?
        for dayOffset in 0...2 {
            guard let day = cal.date(byAdding: .day, value: dayOffset, to: cal.startOfDay(for: now)) else { continue }
            for t in dailyTimes {
                guard let d = cal.date(bySettingHour: t.hour, minute: t.minute, second: 0, of: day) else { continue }
                if d > now, best == nil || d < best! { best = d }
            }
            if best != nil { break }
        }
        return best
    }

    /// 启动/重设定时器：按「下一个时间点」排一个一次性定时器，
    /// 跑完再排下一个。比固定间隔更贴近用户预期。
    private func reschedule() {
        timer?.invalidate()
        timer = nil
        guard enabled, let next = nextFireDate() else { return }
        // 最近的时间点就是「现在这一刻」时（比如用户刚好在这一点打开设置），
        // 不能立刻跑，排到下一个时间点，免得开着设置页就触发一场巡检。
        let interval = max(5, next.timeIntervalSinceNow)
        let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in
                _ = await self?.checkAll()
                self?.reschedule()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        DistLog.write("watch-schedule next in \(Int(interval))s at \(dailyTimes.map(\.text).joined(separator: ","))")
    }

    // MARK: - 检查

    /// 检查单个追更。
    /// 返回一句人类可读的结果，供界面显示。
    func check(watchId: UUID) async -> String {
        guard let w = ResourceCenter.shared.watches.first(where: { $0.id == watchId }) else {
            return "追更项已不存在"
        }
        let r = await runOne(w)
        return r.line.isEmpty ? "《\(w.title)》已是最新" : r.line
    }

    /// 检查全部。
    /// 推送文案照 Mediary Scout 的格式：
    ///   - **剧名 第 1 季** — 新增 E20、E21 · 约 2.9 GB
    ///   - **剧名 第 1 季** — 缺 E197、E198…
    /// 其余已是最新：xxx、yyy
    func checkAll() async -> String {
        guard !busy else { return "正在检查中，稍候" }
        busy = true
        defer { busy = false }

        let center = ResourceCenter.shared
        guard center.isQuarkConnected else { return "还没连接夸克网盘" }
        // 用户规则（2026-12-22 更新）：巡检以「网盘 剧集/电影 两个文件夹里实际存在的剧目录」为唯一基准。
        // 不管是不是在 App 里搜过、哪怕是在夸克 App 里手写新建的剧名文件夹都巡检；
        // 在网盘 App 里删掉的剧（包括电影/剧集里的文件夹）一律不再巡检、不再重新建回来。
        // 严格按「分类 + 剧名」匹配，避免电影里删掉的《东京复仇者》被剧集里同名 watch 当成电影又存回去。
        guard let live = await Self.liveShowFolderEntries() else {
            DistLog.write("watch-schedule 读不到网盘剧集/电影目录，跳过本轮巡检（绝不按旧追更列表补存）")
            return "读不到网盘目录，本轮巡检跳过"
        }
        var targets: [ResourceCenter.Watch] = []
        for entry in live {
            let clean = TransferService.normalizeShowFolder(entry.name)
            guard !clean.isEmpty else { continue }
            let isMovie = entry.folder == .movie
            if let existing = center.watches.first(where: { w in
                w.mediaFolder == entry.folder &&
                (ShareRules.folderIsShow(entry.name, show: w.title)
                    || ShareRules.folderIsShow(clean, show: w.title))
            }) {
                if !existing.enabled { center.updateWatch(id: existing.id) { $0.enabled = true } }
                // 分类一律锁死为网盘实际所在目录，TMDB 不得再改（否则电影里删掉的剧会被剧集同名 watch 重建回电影）
                if existing.isMovie != isMovie || !existing.folderWasLearned {
                    center.updateWatch(id: existing.id) { $0.isMovie = isMovie; $0.folderWasLearned = true }
                }
                if let fresh = center.watches.first(where: { $0.id == existing.id }),
                   !targets.contains(where: { $0.id == fresh.id }) {
                    targets.append(fresh)
                }
            } else {
                // 搜索关键词用去掉 `(年份)` 的纯剧名，资源站通常不带年份
                var searchName = clean
                if let r = searchName.range(of: #"\s*\(\d{4}\)\s*$"#, options: .regularExpression) {
                    searchName.removeSubrange(r)
                }
                if searchName.isEmpty { searchName = clean }
                let created = center.addWatch(.init(title: clean, keyword: searchName,
                                                   folder: entry.folder.rawValue,
                                                   enabled: true, isMovie: isMovie,
                                                   folderWasLearned: true))
                if !targets.contains(where: { $0.id == created.id }) { targets.append(created) }
            }
        }
        if targets.isEmpty { return "网盘剧集/电影文件夹里没有需要巡检的剧" }
        DistLog.write("watch-targets 网盘实际目录 \(live.count) 个 -> 巡检 \(targets.count) 部：\(targets.map { "\($0.mediaFolder.rawValue)/\($0.title)" }.joined(separator: "、"))")

        var lines: [String] = []      // 有更新的
        let gaps: [String] = []       // 有缺集的
        var fresh: [String] = []      // 已是最新的
        var skipped: [String] = []    // 已观看的集都删掉了，没有要补的
        var failed: [String] = []
        for w in targets {
            // 1) 手动链接优先：先查用户自己保存的那条分享（快、准）。
            //    2026-12-22 用户要求：这条分享一旦失效 / 不再更新，
            //    就自动去资源站全局搜索，换一条还在更新的分享，不能停在死链上。
            var manualDelivered = false
            // 优先检查「当时保存的那条分享」：手动链接页加的，或搜索结果里保存成功时记下的 lastShareURL。
            // 它带来了新集就只用它；失效 / 没新增 / 只剩已观看集才交给下面的全站搜索兜底。
            var savedLink = center.manualShares.first(where: { $0.folder == w.mediaFolder && $0.title == w.title })
            if savedLink == nil, !w.lastShareURL.isEmpty {
                var tmp = ResourceCenter.ManualShare(title: w.title, url: w.lastShareURL, folder: w.mediaFolder)
                tmp.watchedFrom = w.watchedFrom
                tmp.watchedTo = w.watchedTo
                tmp.watchedEnabled = w.watchedEnabled
                tmp.watchedSeason = w.watchedSeason
                tmp.watchedPartsText = w.watchedPartsText
                savedLink = tmp
            }
            if manualOnly, let manual = savedLink {
                let r = await runManual(manual)
                if case .added = r.state {
                    lines.append(r.line)
                    manualDelivered = true
                } else {
                    // 失效 / 没新增 / 只剩已观看集：都交给下面的全局搜索兜底
                    DistLog.write("《\(w.title)》保存的链接未带来新集，自动全局搜索兜底")
                }
            }
            if manualDelivered { continue }

            // 2) 全局搜索兜底：runOne 会搜全部资源站，死链自动换下一条，
            //    并沿用「只补比网盘已存最大集更新的集」增量规则（缺的中间集不补）。
            let r = await runOne(w)
            switch r.state {
            case .added:      lines.append(r.line)
            case .noChange:   fresh.append(r.line.isEmpty ? "《\(w.title)》已是最新" : r.line)
            case .skipped:    skipped.append(r.line)
            case .failed:     failed.append(r.line)
            }
        }
        lastRunAt = Date()

        var body = lines.joined(separator: "\n")
        if !gaps.isEmpty {
            if !body.isEmpty { body += "\n" }
            body += gaps.joined(separator: "\n")
        }
        if !failed.isEmpty {
            if !body.isEmpty { body += "\n" }
            body += failed.joined(separator: "\n")
        }
        if !skipped.isEmpty {
            if !body.isEmpty { body += "\n" }
            body += skipped.joined(separator: "\n")
        }
        if !fresh.isEmpty {
            if !body.isEmpty { body += "\n\n" }
            body += "其余已是最新（\(fresh.count) 部）：\n  " + fresh.joined(separator: "\n  ")
        }
        if body.isEmpty { body = "全部已是最新，没有更新" }
        // 标题带上结果概览：用户一眼就知道这次有没有新集、几部失败。
        // 以前标题固定「每日巡检」、正文里大量空行，手机上只看到一句没有信息量的话。
        let head = [
            lines.isEmpty ? "" : "新增 \(lines.count) 部",
            failed.isEmpty ? "" : "\(failed.count) 部失败",
            skipped.isEmpty ? "" : "\(skipped.count) 部已看完不补",
            "其余 \(fresh.count) 部已是最新",
        ].filter { !$0.isEmpty }.joined(separator: " · ")
        Bark.push(title: "巡检 · \(head)", body: body)

        if !lines.isEmpty { return "转存 \(lines.count) 部，其余 \(fresh.count) 部无更新" }
        if !skipped.isEmpty && lines.isEmpty { return "没有新集要补（\(skipped.count) 部已看完的集不补）" }
        return "全部无更新（\(fresh.count) 部）"
    }

    /// 跑一条手动剧集链接：固定用用户给的分享，有新集才存，存完立刻整理改名。
    private func runManual(_ share: ResourceCenter.ManualShare) async -> CheckResult {
        let center = ResourceCenter.shared
        let before = await localAudit(name: share.title, folder: share.folder)
        // 已观看区间：这段用户自己看完了、在夸克 App 里删掉了，巡检不许补回来。
        // 用户的原话：「我写 1 到 15 集已观看勾选上，这 15 集就不用补了，就更新多出来的」。
        let outcome = await TransferService.checkManualSeriesLink(share, center: center,
                                                                   skipRange: share.watchedRange)
        center.updateWatchByName(share.title) { $0.checkedAt = Date() }

        guard outcome.ok else {
            if outcome.message.contains("没有") || outcome.message.contains("已是最新")
                || outcome.message.contains("没有新增") {
                // 就算没更新也写清现在目录里有多少集，别只甩一句「已是最新」
                return CheckResult(state: .noChange, line: "《\(share.title)》\(Self.stockText(before.keys))，这次没有新增")
            }
            center.updateManualShare(id: share.id, error: outcome.message)
            return CheckResult(state: .failed, line: "**\(share.title)** — 手动链接失败：\(outcome.message)")
        }

        let organized = await TransferService.organizeAfterTransfer(folder: share.folder,
                                                                     name: share.title, title: share.title)
        center.updateManualShare(id: share.id, lastImportedAt: Date(),
                                 error: organized.renamed ? "" : "转存成功，但改名待补")
        let after = await localAudit(name: organized.name.isEmpty ? share.title : organized.name,
                                     folder: share.folder)
        let added = Array(Set(after.keys).subtracting(Set(before.keys))).sorted()
        let addedCount = added.isEmpty ? outcome.addedKeys.count : added.count
        if addedCount == 0 {
            return CheckResult(state: .noChange, line: "《\(share.title)》\(Self.stockText(after.keys))，这次没有新增")
        }
        center.updateWatchByName(share.title) {
            $0.maxSeen = max($0.maxSeen, after.maxEpisode)
            if after.maxEpisode > 0 { $0.lastEpisode = String(after.maxEpisode) }
            $0.lastError = ""
        }
        // 推送正文：原来几集（每集名字）→ 这次新增几集（每集名字）→ 目录 / 改名状态
        var o = outcome
        if o.addedKeys.isEmpty { o.addedKeys = added }
        if o.addedEpisodes.isEmpty { o.addedEpisodes = added.map(\.episode) }
        let finalName = organized.name.isEmpty ? share.title : organized.name
        o.organizedAs = finalName
        var extra: [String] = []
        let size = Self.sizeText(outcome.addedBytes)
        if !size.isEmpty { extra.append("本次新增约 \(size)") }
        let body = await TransferService.pushSummary(outcome: o, folder: share.folder,
                                                     finalName: finalName,
                                                     renamed: organized.renamed,
                                                     extra: extra)
        return CheckResult(state: .added, line: body)
    }

    /// 网盘「剧集」与「电影」两个分类下实际存在的剧文件夹（只读，不创建任何目录）。
    /// 返回 nil 表示读不到（网络/登录问题）：此时跳过本轮巡检，绝不退回旧追更列表把已删的剧存回来。
    private struct LiveShowEntry {
        let name: String
        let folder: ResourceCenter.MediaFolder
    }

    private static func liveShowFolderEntries() async -> [LiveShowEntry]? {
        let center = ResourceCenter.shared
        guard center.isQuarkConnected else { return nil }
        let client = QuarkClient(cookie: center.quarkCookie)
        let rootId = center.rootFid.isEmpty ? "0" : center.rootFid
        guard let rootItems = try? await client.listAllItems(directoryId: rootId) else { return nil }
        var out: [LiveShowEntry] = []
        for folder in [ResourceCenter.MediaFolder.tv, .movie] {
            guard let cat = rootItems.first(where: { $0.isDir && $0.name == folder.rawValue }) else { continue }
            guard let items = try? await client.listAllItems(directoryId: cat.fid) else { return nil }
            for it in items where it.isDir {
                out.append(LiveShowEntry(name: it.name, folder: folder))
            }
        }
        return out
    }

    /// 本地目录里现在有哪些「季 + 集」（用来看手动链接这次真的多了哪几集）。
    /// 必须带季：第一季第 1 集已经在的时候，第二季第 1 集也算新的一集。
    private func localAudit(name: String, folder: ResourceCenter.MediaFolder = .tv) async -> (keys: [EpKey], maxEpisode: Int) {
        let center = ResourceCenter.shared
        guard center.isQuarkConnected else { return ([], 0) }
        let client = QuarkClient(cookie: center.quarkCookie)
        do {
            let rootId = center.rootFid.isEmpty ? "0" : center.rootFid
            let cat = try await client.findOrCreateFolder(name: folder.rawValue, parentId: rootId)
            let show = try await client.findOrCreateFolder(name: TransferService.normalizeShowFolder(name), parentId: cat)
            let keys = await TransferService.existingEpisodes(client: client, directoryId: show, season: 0)
            return (Array(keys).sorted(), keys.map(\.episode).max() ?? 0)
        } catch {
            return ([], 0)
        }
    }

    /// 一次巡检的结果。
    private struct CheckResult {
        enum State { case added, noChange, failed, skipped }
        var state: State
        var line: String = ""
    }

    /// 跑一部剧：搜资源站 → 挑一条最合适的夸克分享 → 一次「获取」把新集补进去。
    ///
    /// 这里不要求搜到的那条标题「集号更大」才算更新——历史合集经常一直挂着
    /// 289 集，真更新时资源站会换新链接。判断是否真的新的依据是
    /// 「链接没见过」+「成功转存后回读到的最大集号变大」。
    private func runOne(_ w: ResourceCenter.Watch) async -> CheckResult {
        let center = ResourceCenter.shared
        // 先确认这一部是剧集还是电影：TMDB 优先、名字写法兜底。
        // 以前一律按手动选的分类走，电影追着就进了「剧集」，改名也跟着错。
        await center.refineMediaType(id: w.id)
        var w = center.watches.first(where: { $0.id == w.id }) ?? w
        // 走到了「自己搜资源站」这条路，说明这条追更是真的在追更（不再只是手动链接的影子）。
        // 以后删手动链接就不会把它一起删掉。
        if w.manualLinkOwned {
            center.updateWatch(id: w.id) { $0.manualLinkOwned = false }
            w.manualLinkOwned = false
        }
        let folder = w.mediaFolder

        // 第一步先把名字做对：网盘里的目录名统一成 TMDB 正式名（`鬼谜东宫 (2026)`），
        // 存进去的目录名对不对，决定了后面整套改名能不能正常跑。
        let official = await center.resolvedFolderName(w.title, kind: folder == .movie)
        let oldTitle = w.title
        if !official.isEmpty, official != w.title,
           TransferService.normalizeShowFolder(official) != TransferService.normalizeShowFolder(w.title) {
            center.updateWatch(id: w.id) { $0.title = official }
            if let fresh = center.watches.first(where: { $0.id == w.id }) { w = fresh }
            // 老名字的目录如果还在，后面 renameAfterTransfer 会把它挪成正式名
            TimedScheduler.shared.log("目录名定为「\(official)」（原名 \(oldTitle)）")
        }

        // 0. 本地进度（目录里已有的集号）
        let audit = await auditLocal(w: w)
        let carried: Set<String> = Set(w.seenUrls)
        if let maxSeen = audit?.maxEpisode, maxSeen > w.maxSeen {
            center.updateWatch(id: w.id) { $0.maxSeen = maxSeen }
            let local = String(maxSeen)
            if (Int(w.lastEpisode) ?? 0) < maxSeen { center.updateWatch(id: w.id) { $0.lastEpisode = local } }
        }

        // 1. 搜资源站之前：先把已经存下来的这一部整理好——目录名改成 TMDB 正式名字
        //    （`鬼谜东宫 (2026)`）、《电影》里按部改名、《剧集》里视频改成
        //    `剧名 s01e01.ext`。这样就算资源站搜不到/分享失效，库里的东西也始终是整齐的。
        _ = await renameAfterTransfer(w)

        // 1.2 记住「正式目录名」：转存时就直接落到这个目录里（不走临时名、不留壳）
        let officialName = await center.resolvedFolderName(w.title, kind: w.mediaFolder == .movie)
        let transferTitle = officialName.isEmpty ? w.title : officialName

        // 2. 搜资源站
        // 之前转过的链接可能已经不再更新：把用过的都标成「存过」，
        // 排序就会优先用资源站上新发的分享（换别的链接），而不是死磕第一条。
        // 搜两组关键词：剧名本身 + 「剧名 更新/全集」这种，资源站上换链接后常常换个标题，
        // 只搜剧名会漏掉后面补集的那些分享。
        let bare = TransferService.normalizeShowFolder(w.title)
        var keywords = [w.keyword.isEmpty ? bare : w.keyword]
        for extra in [bare + " 更新", bare + " 全集"] where !keywords.contains(extra) { keywords.append(extra) }
        var results: [ResourceSearch.Result] = []
        for kw in keywords {
            results += await ResourceSearch.search(kw)
        }
        if results.isEmpty { results = [ResourceSearch.Result]() }
        let known = carried.union(Set(center.history.filter { $0.title == w.title }.map(\.url)))
        if !known.isEmpty {
            center.previouslyUsedURLs.formUnion(known)
            defer { center.previouslyUsedURLs.subtract(known) }
        }
        let outcome = await TransferService.acquire(
            candidates: results,
            title: transferTitle,
            folder: folder,
            watchId: w.id,
            policy: .all,
            center: center,
            maxAttempts: 8,      // 前几条可能失效/被取消分享/不更新，多试几条，绝不停在半路
            // 打了勾的「已观看」区间：这段不补转存；区间外（比如 200 集以后的新集）照常存、照常更新
            skipRange: w.watchedRange,
            skipText: w.watchedRangeText
        )

        center.updateWatch(id: w.id) { $0.checkedAt = Date() }

        if !outcome.ok {
            if outcome.message.contains("没有可转存") {
                return CheckResult(state: .noChange)
            }
            // 分享里剩下的全是「已观看」那段（用户看完在网盘里删了）：这不是失败，
            // 不用换链接、不用报错，等它更新到区间外的新集自然会存。
            if outcome.message.contains("只有已观看的集") {
                return CheckResult(state: .skipped,
                                   line: "**\(w.title)** — \(w.watchedRangeText)已看过，不用补；等更新到后面的新集再转存")
            }
            center.updateWatch(id: w.id) { $0.lastError = outcome.message }
            return CheckResult(state: .failed, line: "**\(w.title)** — 巡检失败：\(outcome.message)")
        }

        // 转存完紧接着再把这一部改一遍：刚存进来的新集也一起归位（只动这一部，不扫全盘）
        let renameNote = await renameAfterTransfer(w)

        // 2. 回读本地目录，确认集号真的变大了
        let after = await auditLocal(w: w)
        let beforeMax = audit?.maxEpisode ?? w.maxSeen
        let afterMax = after?.maxEpisode ?? beforeMax
        let have = after?.episodes ?? []
        let added = outcome.addedEpisodes
        // 已观看那段不算缺集（用户故意删掉、不想再拉回来）
        let missing = gaps(in: have, skip: w.watchedRange)

        if !added.isEmpty || afterMax > beforeMax || beforeMax == 0 {
            center.updateWatch(id: w.id) {
                $0.maxSeen = afterMax
                if afterMax > 0 { $0.lastEpisode = String(afterMax) }
                // 全站兜底换用了新分享：把「当时保存的链接」也更新成新的，下次优先查它
                if !outcome.usedURL.isEmpty { $0.lastShareURL = outcome.usedURL }
            }
            _ = renameNote
            // 推送正文必须写清楚：原来有哪几集（每集叫什么）、这次新增哪几集（每集叫什么）、
            // 现在共几集、缺哪几集、目录在哪、改名完成没有。
            // 以前这里只写「新增 E20、E21」，手机上等于什么都没说。
            var o = outcome
            if o.addedEpisodes.isEmpty { o.addedEpisodes = added }
            let finalName = outcome.organizedAs.isEmpty ? transferTitle : outcome.organizedAs
            o.organizedAs = finalName
            var extra: [String] = []
            let size = Self.sizeText(outcome.addedBytes)
            if !size.isEmpty { extra.append("本次新增约 \(size)") }
            if !missing.isEmpty { extra.append("还缺：\(compactRanges(missing))") }
            if outcome.switched > 0 { extra.append("原分享没更新，已换用第 \(outcome.switched + 1) 条链接") }
            if !outcome.renamed { extra.append("⚠️ 已存进网盘，但改名没完成（下次巡检会再试）") }
            let body = await TransferService.pushSummary(outcome: o, folder: folder,
                                                         finalName: finalName,
                                                         renamed: outcome.renamed,
                                                         extra: extra)
            if !outcome.renamed { TimedScheduler.shared.log("《\(w.title)》改名未完成，推送里已注明") }
            // 巡检的推送只在 checkAll 里发一次（以前这里也推，等于同一条消息发两遍）
            return CheckResult(state: .added, line: body)
        }

        // 没新增：也要说清目录里现在有多少集，别只写一句「已是最新」
        return CheckResult(state: .noChange,
                           line: "《\(w.title)》\(Self.stockText(Set(have)))，这次没有新增")
    }

    /// 转存完立刻改名（只改这一部）。
    ///
    /// 以前「定时改名」是另一套独立定时点，要到点再把整个库扫一遍；
    /// 现在保存资源的同时就把这一部改好，推送里带一句「已改名 N 个」。
    private func renameAfterTransfer(_ w0: ResourceCenter.Watch) async -> String {
        // 转存完先去磁盘上看一眼落进了 剧集/ 还是 电影/，那是最终事实
        _ = await ResourceCenter.shared.confirmFromDisk(id: w0.id)
        let w = ResourceCenter.shared.watches.first(where: { $0.id == w0.id }) ?? w0
        let name = TransferService.normalizeShowFolder(w.title)
        let settings = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        let user = settings.string(forKey: "lastKnownAdminUsername") ?? "admin"
        let pass = settings.string(forKey: "lastKnownAdminPassword") ?? "admin"
        // 整部整理：乱名字的目录改成 TMDB 正式名字（`鬼谜东宫 (2026)`），
        // 视频改成 `剧名 s01e01.ext` / `片名.ext`
        //
        // 剧集走「手动改名」规则：只改名，不搬文件、不删任何文件、不会按电影规则改。
        // （以前这里调 TimedRename：它会把子文件夹里的文件搬空、把「重复集」删掉，
        //   还会因为 TMDB 判成 movie 把整部剧按片名改 —— 用户看到的「文件被删了」就是这个。）
        var r = ""
        if w.mediaFolder == .movie {
            r = await TimedRename.organize(folder: w.mediaFolder, currentName: name,
                                           username: user, password: pass)
        } else {
            let client = QuarkClient(cookie: ResourceCenter.shared.quarkCookie)
            let rootId = ResourceCenter.shared.rootFid.isEmpty ? "0" : ResourceCenter.shared.rootFid
            if let cat = try? await client.findOrCreateFolder(name: ResourceCenter.MediaFolder.tv.rawValue, parentId: rootId) {
                // 目录名保持原样，只改里面的文件名
                let res = await ManualOrganize.organizeTV(showName: name, officialName: "",
                                                          client: client, categoryId: cat)
                r = res.note
                if !res.lines.isEmpty { r += "\n" + res.lines.joined(separator: "\n") }
            } else {
                r = "\(name)：目录不存在"
            }
        }
        TimedScheduler.shared.log("巡修改名 \(name)：\(r.replacingOccurrences(of: "\n", with: " / "))")
        TimedRename.lastRenamedThisCall = 0
        guard r.contains("改名 ") || r.contains("删除同集重复") else { return "" }
        // 「走马上任：改名 2 个，跳过已规范 39 个\n  旧名 → 新名…」→ 只留前半句
        let head = r.split(separator: "\n").first.map(String.init) ?? r
        if let colon = head.firstIndex(of: "：") {
            return "已改名 " + head[head.index(after: colon)...]
        }
        return "已改名"
    }

    /// 推送正文一行：`- **剧名 第 1 季** — 新增 E20、E21 · 约 2.9 GB`，有缺集再补一句。
    private func newsLine(title: String, added: [Int], size: String, missing: [Int], renamed: String = "") -> String? {
        var parts: [String] = []
        if !added.isEmpty {
            let head = added.count > 20
                ? "新增 E\(added.first!)–E\(added.last!) · 共 \(added.count) 集"
                : "新增 " + added.map { "E\($0)" }.joined(separator: "、")
            parts.append(head)
            // 每一集都写出来（用户要求：巡检推送要说清更新了哪几集）
            if added.count <= 30 {
                parts.append(added.map { "E\($0)" }.joined(separator: "、"))
            }
        }
        if !size.isEmpty { parts.append("约 \(size)") }
        guard !parts.isEmpty else { return nil }
        var line = "- **\(title)** — " + parts.joined(separator: " · ")
        if !renamed.isEmpty { line += " · \(renamed)" }
        if !missing.isEmpty { line += "\n  缺 " + compactRanges(missing) }
        return line
    }

    /// 字节数 → `2.9 GB`
    static func sizeText(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        let gb = Double(bytes) / 1_073_741_824
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        return String(format: "%.0f MB", Double(bytes) / 1_048_576)
    }

    /// 「已是最新：目录里共 N 集（第 a–b 集）」——带季的版本：多季时按季分别写。
    static func stockText(_ keys: [EpKey]) -> String {
        guard !keys.isEmpty else { return "已是最新（目录里还没有集）" }
        let seasons = Set(keys.map(\.season))
        if seasons.count > 1 {
            let grouped = Dictionary(grouping: keys, by: \.season)
            let parts = grouped.keys.sorted().map { s -> String in
                let eps = grouped[s]!.map(\.episode).sorted()
                return "第 \(s) 季 \(eps.count) 集（第 \(eps.first ?? 0)–\(eps.last ?? 0) 集）"
            }
            return "已是最新：目录里共 \(keys.count) 集（" + parts.joined(separator: "，") + "）"
        }
        let eps = keys.map(\.episode).sorted()
        return "已是最新：目录里共 \(keys.count) 集（第 \(eps.first ?? 0)–\(eps.last ?? 0) 集）"
    }

    static func stockText(_ eps: Set<Int>) -> String {
        guard let lo = eps.min(), let hi = eps.max() else { return "已是最新（目录里还没有集）" }
        return "已是最新：目录里共 \(eps.count) 集（第 \(lo)–\(hi) 集）"
    }

    /// 把集号压成区间：`E197–E230、E233`。
    private func compactRanges(_ nums: [Int]) -> String {
        guard !nums.isEmpty else { return "" }
        var out: [String] = []
        var start = nums[0], prev = nums[0]
        for n in nums.dropFirst() {
            if n == prev + 1 { prev = n; continue }
            out.append(start == prev ? "E\(start)" : "E\(start)–E\(prev)")
            start = n; prev = n
        }
        out.append(start == prev ? "E\(start)" : "E\(start)–E\(prev)")
        return out.joined(separator: "、")
    }

    /// 缺哪些集。
    ///
    /// 「从 1 连到最大集」会被囤积包坑：目录里要是躺着 1–196 集会话，
    /// 那么 200–278 每一集都会被算成缺。所以只按**平均每隔几集有一个文件**
    /// 往回推一段，比平均疏得多的才算真缺。
    /// `skip` 是打了勾的「已观看」区间：这段不算缺（用户故意删掉不占网盘），
    /// 区间之后（比如第 200 集）照常算缺、照常补。
    private func gaps(in have: [Int], skip: ClosedRange<Int>? = nil) -> [Int] {
        guard let top = have.max(), top > 0, have.count > 1 else { return [] }
        let step = Double(top) / Double(have.count)
        let from = max(1, top - Int(step * 3))
        let set = Set(have)
        return (from...top).filter { !set.contains($0) && !(skip?.contains($0) ?? false) }
    }

    /// 列一下本地剧名目录，返回最大集号与文件数。
    private func auditLocal(w: ResourceCenter.Watch) async -> (maxEpisode: Int, files: Int, episodes: [Int])? {
        let center = ResourceCenter.shared
        guard center.isQuarkConnected else { return nil }
        let client = QuarkClient(cookie: center.quarkCookie)
        // 用判好的 剧集/电影（TMDB 学过、或磁盘上看过），别再拿手动选的分类
        let folder = w.mediaFolder
        do {
            let rootId = center.rootFid.isEmpty ? "0" : center.rootFid
            let categoryId = try await client.findOrCreateFolder(name: folder.rawValue, parentId: rootId)
            let showId = try await client.findOrCreateFolder(name: TransferService.normalizeShowFolder(w.title), parentId: categoryId)
            let videos = await TransferService.listVideos(client: client, directoryId: showId)
            var eps: [Int] = []
            for v in videos { eps.append(contentsOf: TransferService.episodes(in: v.name)) }
            return (eps.max() ?? 0, videos.count, Array(Set(eps)).sorted())
        } catch {
            return nil
        }
    }

    private enum Keys {
        static let enabled = "rc.watch.enabled"
        static let interval = "rc.watch.interval"
        static let lastRun = "rc.watch.lastRun"
        static let times = "rc.watch.times"
        /// 独立定时改名是否暂停（巡检开着且并入了改名时为 true）
        static let renamePaused = "timedRenamePaused"
        static let renameTogether = "rc.watch.renameTogether"
        static let manualOnly = "rc.watch.manualOnly"
    }
}
