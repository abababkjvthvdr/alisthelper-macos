import Foundation

/// 应用级定时器：App 一启动就跑，不依赖是否打开改名窗口。
final class TimedScheduler {
    static let shared = TimedScheduler()
    /// 用 DispatchSourceTimer 而不是 Timer：放在自己串行队列上跑，
    /// 主线程再忙也不会把定时器饿死（之前就是主线程 95% 空转导致到点不触发）
    private var source: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.local.AListHelper.timed", qos: .utility)
    private(set) var lastStatus = ""

    func start() {
        guard source == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 20, leeway: .seconds(2))
        t.setEventHandler { [weak self] in
            // 回到主线程做 UI 相关的判断，避免数据竞争
            DispatchQueue.main.async { self?.tick() }
        }
        t.resume()
        source = t
    }

    /// 已跑记录：`id|HH:mm`（当天）。带上跑的时刻，才能判断「是这个时间点跑的」，
    /// 而不是「今天这个时间点已经跑过」——旧版只记 id，导致改过时间/误补跑之后整天被挡住。
    private func loadRanMarks() -> (day: String, marks: [String: Int]) {
        let d = UserDefaults.standard
        let day = d.string(forKey: "timedRanDay") ?? ""
        var out: [String: Int] = [:]
        for raw in d.stringArray(forKey: "timedRanIDs") ?? [] {
            let parts = raw.split(separator: "|")
            guard parts.count == 2, parts[1].split(separator: ":").count == 2 else { continue }
            let hh = Int(parts[1].split(separator: ":")[0]) ?? -1
            let mm = Int(parts[1].split(separator: ":")[1]) ?? -1
            if hh >= 0, mm >= 0 { out[String(parts[0])] = hh * 60 + mm }
        }
        return (day, out)
    }

    private func saveRanMarks(_ day: String, _ marks: [String: Int]) {
        let d = UserDefaults.standard
        d.set(day, forKey: "timedRanDay")
        d.set(marks.map { k, v in "\(k)|\(String(format: "%02d:%02d", v / 60, v % 60))" }, forKey: "timedRanIDs")
    }

    private func today() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    private var lastDailyReportDay = ""

    /// 每天 00:30 推送当天汇总
    private func dailyReportIfNeeded(_ now: DateComponents) {
        let hour = now.hour ?? 0, minute = now.minute ?? 0
        guard hour == 0, minute == 30 else { return }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        let day = f.string(from: Date())
        guard lastDailyReportDay != day else { return }
        lastDailyReportDay = day
        let text = DailyReport.summary()
        TimedScheduler.bark("OpenList 今日汇总", text)
        log("每日汇总已推送：\(text.replacingOccurrences(of: "\n", with: " / "))")
        DailyReport.reset()
    }

    private func tick() {
        let cal = Calendar.current
        let now = cal.dateComponents([.hour, .minute, .day], from: Date())
        dailyReportIfNeeded(now)
        // 「定时改名」总开关由改名窗口里的 Toggle 控制，必须真正生效：
        // 用户关掉后，即使时间点列表还在，也不再执行任何定时改名。
        guard UserDefaults.standard.object(forKey: "timedRenameEnabled") as? Bool ?? true else { return }
        // 定时改名和巡检是两条独立的线：巡检只负责“检查分享链接有没有新集”，
        // 定时改名只负责“到点把网盘里的文件夹按规则改名”。这里不读任何巡检开关。
        let list = TimedRename.loadSchedules()
        guard !list.isEmpty else { return }
        let settings = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        let port = settings.integer(forKey: "port")
        let user = settings.string(forKey: "lastKnownAdminUsername") ?? "admin"
        let pass = settings.string(forKey: "lastKnownAdminPassword") ?? "admin"
        guard let base = URL(string: "http://127.0.0.1:\(port == 0 ? 5245 : port)/dav/") else { return }

        var (ranDay, marks) = loadRanMarks()
        let todayStr = today()
        if ranDay != todayStr { marks = [:] }

        let hour = now.hour ?? 0, minute = now.minute ?? 0
        let nowMinutes = hour * 60 + minute

        // 已到点的时间点；「跑过」只认：这个时间点的那一分钟（或之后两分钟内）确实执行过。
        // 旧版只记 id，改过时间就整天不跑 —— 这里不再被那类旧记录挡住。
        _ = marks
        // 到点判定：
        //   · 时间点就是当前这一分钟 → 跑
        //   · 已经过去的时间点（电脑睡眠/程序没开错过）→ 补跑一次（当天只补一次）
        // 以前用「现在时间 >= 时间点」判断，00:00 这种点在任何时刻都成立，
        // 结果一整天每 20 秒补跑一次，还不停推送。
        // 严格到点：只有「当前这一分钟 == 设定的时间点」才执行。
        // 不补跑、不提前——以前用 >= 判断，00:00 会在任何时刻成立，
        // 导致一整天每 20 秒跑一次、还不停推送。
        let pending = list
            .filter { sch in !hasDoneToday(sch.id) }
            .filter { sch in sch.hour * 60 + sch.minute == nowMinutes }

        // 到点判定：
        //   · 精确到点（当前分钟 == 时间点）→ 跑
        //   · 错过的那几个（电脑睡眠/程序没开）→ 醒来后补跑**最近的一个**
        // 不再用 timedCaughtUpDay 把当天后面的时间点一起封死。
        let sortedPending = pending.sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
        guard let sch = sortedPending.first else { return }
        _ = (hour, minute)
        log("到点执行 定时 \(String(format: "%02d:%02d", sch.hour, sch.minute))")
        runSchedule(sch, base: base, username: user, password: pass)
    }


    /// 记录“这个时间点今天已经完成”。存 id 即可：当天完成过的点不再重复执行。
    private func markDoneToday(_ id: UUID, at minutes: Int) {
        let d = UserDefaults.standard
        let day = today()
        var set = Set(d.stringArray(forKey: "timedDoneDay_\(day)") ?? [])
        set.insert(id.uuidString)
        d.set(Array(set), forKey: "timedDoneDay_\(day)")
        // 顺手清掉前几天的，别让配置无限膨胀
        for key in d.dictionaryRepresentation().keys where key.hasPrefix("timedDoneDay_") && key != "timedDoneDay_\(day)" {
            d.removeObject(forKey: key)
        }
        _ = minutes
    }

    private func hasDoneToday(_ id: UUID) -> Bool {
        let d = UserDefaults.standard
        let set = Set(d.stringArray(forKey: "timedDoneDay_\(today())") ?? [])
        return set.contains(id.uuidString)
    }


    /// 「立即执行」：用**定时改名同一套逻辑**马上跑一次（不等待时间点）。
    /// 界面上的按钮调用它，方便验证；不写入"今天已跑"，所以不会影响正常定时。
    @MainActor
    func runNowWithTimedLogic() {
        let list = TimedRename.loadSchedules()
        guard !list.isEmpty else {
            lastStatus = "还没有时间点，先添加一个"
            return
        }
        // 选最近的那个时间点作为模板（文件夹、模式都用它）
        let sch = list.max { ($0.hour, $0.minute) < ($1.hour, $1.minute) }!
        let settings = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        let port = settings.integer(forKey: "port")
        let user = settings.string(forKey: "lastKnownAdminUsername") ?? "admin"
        let pass = settings.string(forKey: "lastKnownAdminPassword") ?? "admin"
        guard let base = URL(string: "http://127.0.0.1:\(port == 0 ? 5245 : port)/dav/") else { return }
        if isRunning {
            lastStatus = "正在执行中，稍后再试"
            return
        }
        isRunning = true
        log("手动立即执行（按定时改名逻辑）")
        Task { @MainActor in
            let result = await TimedScheduler.shared.execute(sch: sch, base: base, username: user, password: pass)
            self.isRunning = false
            self.lastStatus = result
            self.log("立即执行完成：\(result.replacingOccurrences(of: "\n", with: " / "))")
            TimedScheduler.bark("立即执行完成", result)
        }
    }

    /// 是否已有一次定时改名在跑
    private var isRunning = false
    /// 等待执行的时间点（当前这个在跑时，后面到点的排队，不会被吞掉）
    private var pendingQueue: [(sch: TimedRename.Schedule, base: URL, user: String, pass: String)] = []
    /// 列表里最后一次触发的日志用的时间
    private var lastTickLog = ""

    /// 执行一个定时点（带防重入与"跑完才记录"）
    private func runSchedule(_ sch: TimedRename.Schedule, base: URL, username: String, password: String) {
        // 正在跑别的定时点 → 排进队列，当前这个跑完马上接着跑（不丢）
        if isRunning {
            if !pendingQueue.contains(where: { $0.sch.id == sch.id }) { pendingQueue.append((sch, base, username, password)) }
            log("排队等待：定时 \(String(format: "%02d:%02d", sch.hour, sch.minute))")
            return
        }
        let label = String(format: "%02d:%02d", sch.hour, sch.minute)
        // 先占位，防止下一轮 tick 重复提交；跑完（无论成败）再落盘"已跑"
        isRunning = true
        log("开始执行 定时 \(label)")
        Task { @MainActor in
            let result = await TimedScheduler.shared.execute(sch: sch, base: base, username: username, password: password)
            // 只有真正执行完（无论成功失败都算跑过）才记录，避免"标记了却没跑"
            var (d, marks) = self.loadRanMarks()
            if d != self.today() { d = self.today(); marks = [:] }
            let cal = Calendar.current
            let hm = cal.dateComponents([.hour, .minute], from: Date())
            let nowMin = (hm.hour ?? 0) * 60 + (hm.minute ?? 0)
            marks[sch.id.uuidString] = nowMin
            self.saveRanMarks(d, marks)
            // 关键是这句：把这个时间点记为「今天已经跑完」。
            // v17 漏了它 —— 于是每 20 秒检查一次都当成“还没跑”，
            // 10:30 那个点被无限补跑、无限推送。
            self.markDoneToday(sch.id, at: nowMin)
            self.isRunning = false
            self.lastStatus = result
            self.log("定时 \(label) 完成：\(result.replacingOccurrences(of: "\n", with: " / "))")
            TimedScheduler.bark("定时改名完成 \(label)", result)
            // 队列里还有到点的时间点：立刻接着跑，一天设 7 个也不会漏
            if !self.pendingQueue.isEmpty {
                let next = self.pendingQueue.removeFirst()
                self.log("接着执行 定时 \(String(format: "%02d:%02d", next.sch.hour, next.sch.minute))")
                self.runSchedule(next.sch, base: next.base, username: next.user, password: next.pass)
            }
        }
    }

    /// 真正执行一个定时点
    @MainActor
    private func execute(sch: TimedRename.Schedule, base: URL, username: String, password: String) async -> String {
        // 每次执行前读取界面上的"跳过压缩包"开关
        TimedRename.skipArchivesRuntime =
            UserDefaults.standard.object(forKey: TimedRename.skipArchiveKey) as? Bool ?? true

        // 用户选定的根目录（可多选）；每个根目录的**下一层文件夹就是剧名/片名**。
        // 旧的 Mediary Scout 那套已经废弃（用户删了那个文件夹）。
        // 根目录 = 全局「改名根目录」+ 这个时间点自己挂的文件夹（去重）。
        // 以前只要全局列表非空，时间点自己挂的文件夹就被完全忽略，
        // 于是「10 点让 A 走电影、B 走剧集」根本落不到执行上。
        var roots = TimedRename.loadRoots()
        for f in sch.folders where !f.isEmpty && !roots.contains(f) { roots.append(f) }
        let modeText = roots.map { "\($0)=\(sch.mode(for: $0).title)" }.joined(separator: "，")
        log("定时改名：根目录 \(roots.joined(separator: "、"))（\(modeText)）")
        if roots.isEmpty {
            return "还没选改名的文件夹：在「Infuse 改名」里右键选一个或多个文件夹"
        }

        var allOut: [String] = []
        for rootPath in roots {
            let cand = rootPath.hasPrefix("/kauke") ? rootPath : "/kauke" + rootPath
            guard let rootURL = TimedRename.resolveRootURL(cand, davBase: base) else {
                allOut.append("\(rootPath)：路径无效"); continue
            }
            let children: [RemoteEntry]
            do {
                children = try await WebDAV.list(url: rootURL, username: username, password: password)
            } catch {
                allOut.append("\(rootPath)：读取失败（\(error.localizedDescription)）")
                continue
            }
            let dirs = children.filter { $0.isDirectory }
            // 同一个时间点，不同文件夹可以走不同模式：按这个根目录自己记的模式来
            let rootMode = sch.mode(for: rootPath)
            let quark = QuarkClient(cookie: ResourceCenter.shared.quarkCookie)
            let rootFid = ResourceCenter.shared.rootFid.isEmpty ? "0" : ResourceCenter.shared.rootFid
            let fidForRoot = ResourceCenter.shared.isQuarkConnected
                ? await ManualOrganize.fid(ofPath: cand, client: quark, rootId: rootFid) : nil
            let rootName = rootURL.lastPathComponent.removingPercentEncoding ?? rootURL.lastPathComponent

            // 用户右键选的文件夹**本身就是剧名/片名**（不是「下一层才是剧名」）。
            // 但要是选的是「剧集」「电影」这种分类目录（里面直接躺着好几部剧），
            // 还是按「下一层每部剧各改各的」处理 —— 用结构判断，不靠名字猜。
            if isShowFolder(children, name: rootName) {
                switch rootMode {
                case .movie:
                    allOut.append(await TimedRename.runMovieFolder(dirURL: rootURL, name: rootName,
                                                                   show: TimedRename.stripMetaTags(rootName),
                                                                   username: username, password: password,
                                                                   folderTitle: TimedRename.stripMetaTags(rootName)))
                case .tv:
                    if let fidForRoot, let r = Optional(await ManualOrganize.organize(showFid: fidForRoot,
                                                                                      showName: rootName,
                                                                                      officialName: "",
                                                                                      client: quark)) {
                        var text = r.note
                        if !r.lines.isEmpty {
                            text += "\n" + r.lines.map { "  " + $0 }.joined(separator: "\n")
                        }
                        allOut.append(text)
                        DailyReport.add(show: rootName, renamed: r.renamedCount, skipped: r.skippedCount,
                                        removed: r.movedCount + r.removedDirCount, failed: r.failedCount)
                    } else {
                        allOut.append(await TimedRename.runFolder(path: rootURL.path, davBase: base,
                                                                  username: username, password: password,
                                                                  showOverride: TimedRename.stripMetaTags(rootName),
                                                                  forceSelfSeries: true))
                    }
                }
                continue
            }

            guard !dirs.isEmpty else {
                allOut.append("\(rootPath)：里面没有子文件夹"); continue
            }
            // 只处理**确实有内容**的子目录：空文件夹（比如以前删掉又残留的）不碰，
            // 避免定时改名跑到不存在的目录上、或把空目录挪来挪去。
            var usable: [RemoteEntry] = []
            for d in dirs {
                let inner = (try? await WebDAV.list(url: d.url, username: username, password: password)) ?? []
                if inner.contains(where: { !$0.isDirectory }) { usable.append(d) }
            }
            if usable.isEmpty {
                allOut.append("\(rootPath)：子文件夹里都没有文件，跳过")
                continue
            }
            for d in usable {
                switch rootMode {
                case .movie:
                    // 电影模式：子文件夹名当片名，按年份+部号去重留最大
                    allOut.append(await TimedRename.runMovieFolder(dirURL: d.url, name: d.name,
                                                                   show: TimedRename.stripMetaTags(d.name),
                                                                   username: username, password: password,
                                                                   folderTitle: TimedRename.stripMetaTags(d.name)))
                case .tv:
                    if let categoryFid = fidForRoot {
                        // 剧集模式：和「手动保存链接」改名完全一样
                        let r = await ManualOrganize.organizeTV(showName: d.name, officialName: "",
                                                                client: quark, categoryId: categoryFid)
                        var text = r.note
                        if !r.lines.isEmpty {
                            text += "\n" + r.lines.map { "  " + $0 }.joined(separator: "\n")
                        }
                        allOut.append(text)
                        DailyReport.add(show: d.name, renamed: r.renamedCount, skipped: r.skippedCount,
                                        removed: r.movedCount + r.removedDirCount, failed: r.failedCount)
                    } else {
                        // 网盘里找不到这个目录（或没连夸克）：退回老逻辑
                        allOut.append(await TimedRename.runFolder(path: d.url.path, davBase: base,
                                                                  username: username, password: password,
                                                                  showOverride: TimedRename.stripMetaTags(d.name),
                                                                  forceSelfSeries: true))
                    }
                }
            }
        }

        if allOut.isEmpty {
            return "没有找到任何需要改名的文件夹"
        }
        return allOut.joined(separator: "\n")
    }

    /// 这个文件夹本身是不是一部剧/一部电影（而不是装着好多部剧的分类目录）？
    /// 规则：这一层有视频 → 是；这一层只有季/部子文件夹（第2部、【第三季】、s02）→ 是；
    ///       否则（里面是好几部剧各自的文件夹）→ 不是，按「下一层才是剧名」处理。
    private func isShowFolder(_ items: [RemoteEntry], name: String) -> Bool {
        if items.contains(where: { !$0.isDirectory && TransferService.isVideo($0.name) }) { return true }
        let dirs = items.filter(\.isDirectory)
        if dirs.contains(where: { ManualOrganize.folderSeason($0.name) != nil }) { return true }
        let others = dirs.filter { $0.name != name }
        return others.isEmpty
    }

    /// 推送到所有已配置的 Bark Key（支持多个）
    static func bark(_ title: String, _ body: String) {
        let d = UserDefaults.standard
        let keys = TimedRename.loadBarkKeys().map(\.key).filter { !$0.isEmpty }
        guard !keys.isEmpty else { return }
        let server = d.string(forKey: "barkServer")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (server?.isEmpty == false ? URL(string: server!) : nil) ?? URL(string: "https://api.day.app")!
        for key in keys {
            // 用 POST JSON，而不是把正文塞进 URL：
            // 定时改名的正文现在会逐条列「原名 → 新名」，几十上百条轻松超过 URL 长度上限，
            // 用 GET 会被服务端截断，手机上只能看到前面几条。
            let url = base.appendingPathComponent(key)
            var r = URLRequest(url: url)
            r.httpMethod = "POST"
            r.timeoutInterval = 20
            r.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let payload: [String: String] = [
                "title": title,
                "body": body,
                "group": "AListHelper",
                "level": "timeSensitive",
            ]
            r.httpBody = try? JSONSerialization.data(withJSONObject: payload, options: [])
            URLSession.shared.dataTask(with: r) { _, resp, err in
                if let err {
                    DistLog.write("timed-bark 失败：\(err.localizedDescription)")
                } else if let code = (resp as? HTTPURLResponse)?.statusCode, code != 200 {
                    DistLog.write("timed-bark 返回 \(code)")
                }
            }.resume()
        }
    }

    func log(_ s: String) {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/AListHelperTimed.log")
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else { try? Data(line.utf8).write(to: url) }
    }
}
