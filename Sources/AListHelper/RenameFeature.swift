import SwiftUI
import Foundation
import AppKit

struct RemoteEntry: Identifiable, Hashable {
    let name: String
    let isDirectory: Bool
    let url: URL
    var modified: Date? = nil
    /// 文件大小（PROPFIND 的 getcontentlength），电影改名时要挑最大的那个
    var size: Int64 = 0
    var id: String { url.absoluteString }
}

struct SeasonRule: Identifiable, Equatable {
    let id = UUID()
    var start = "1"
    var end = "12"
    var season = "1"
}

struct RenameRow: Identifiable {
    let id = UUID()
    let entry: RemoteEntry
    var selected = true
    var proposed = ""
    var state = ""
}

@MainActor
final class AppModel: ObservableObject {
    @Published var server: String
    @Published var username: String
    @Published var password: String
    @Published var status = "正在连接 AListHelper…"
    @Published var connected = false
    @Published var currentURL: URL?
    @Published private(set) var rootURL: URL?
    // Stores folders that were successfully left by using “上一级”.  Keeping
    // this separate from the displayed URL makes “下一步” deterministic and,
    // more importantly, means a failed directory request never strands the
    // user in an empty view.
    @Published private(set) var forwardURLs: [URL] = []
    @Published var entries: [RemoteEntry] = []
    @Published var rows: [RenameRow] = []
    @Published var showName = ""
    // The automatic show-root title currently being browsed.  It is deliberately
    // separate from the editable title field so a manual season never pins an
    // old show's name after the user moves to another show folder.
    @Published private var automaticShowRoot: String?
    @Published var manualSeason = ""
    @Published var seasonRules: [SeasonRule] = []
    /// 每个文件夹独立保存自己的范围规则，切换目录时不会串。
    private var rulesByFolder: [String: [SeasonRule]] = [:]
    /// 每个目录里用户手写过的剧名（未手写的不记），用于向下继承。
    private var manualTitles: [String: String] = [:]
    @Published var detectedSeason = 1
    /// 排序：0=名字 A-Z  1=修改时间  2=剧集顺序
    @Published var sortMode = 2
    /// 定时改名总开关：必须持久化，否则每次重新打开改名窗口都会复位成开。
    @Published var scheduleEnabled: Bool = UserDefaults.standard.object(forKey: "timedRenameEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(scheduleEnabled, forKey: "timedRenameEnabled") }
    }
    /// 定时改名时完全跳过 zip：不下载、不解压、不上传
    @Published var skipArchives: Bool = UserDefaults.standard.object(forKey: TimedRename.skipArchiveKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(skipArchives, forKey: TimedRename.skipArchiveKey) }
    }
    @Published var timedRoot: String = {
        // 旧版本把 /Mediary Scout/Anime 写成默认值，那个目录早就删了。
        // 读到这个废弃路径时当作空，避免出现「莫名多出来一个不存在的根目录」。
        let v = UserDefaults.standard.string(forKey: TimedRename.rootKey) ?? ""
        return v.contains("Mediary Scout") ? "" : v
    }()
    @Published var timedSchedules: [TimedRename.Schedule] = TimedRename.loadSchedules()
    @Published var barkKeys: [TimedRename.BarkKey] = TimedRename.loadBarkKeys()
    @Published var barkInput = ""
    @Published var scheduleTime: Date = (UserDefaults.standard.object(forKey: "timedPicker") as? Date)
        ?? Calendar.current.date(from: DateComponents(hour: 3, minute: 0)) ?? Date() {
        didSet { UserDefaults.standard.set(scheduleTime, forKey: "timedPicker") }
    }
    @Published var scheduleStatus = ""
    private var scheduleTimer: Timer?
    private var lastRunMap = Set<String>()
    private var sortByFolder: [String: Int] = [:]
    /// 改名时顺手把当前文件夹改成剧名
    @Published var renameFolderToo = true
    @Published var mode = 0
    @Published var isLoading = false

    var totalVideoCount: Int { rows.count }
    var completedVideoCount: Int { rows.reduce(into: 0) { if $1.state == "已完成" { $0 += 1 } } }
    var renameProgress: Double {
        guard totalVideoCount > 0 else { return 0 }
        return Double(completedVideoCount) / Double(totalVideoCount)
    }
    var renameProgressText: String {
        "视频文件：共 \(totalVideoCount) 个，已完成 \(completedVideoCount) 个"
    }

    init() {
        // The integrated shell uses its own bundle identifier so the embedded
        // original AListHelper can run normally.  Its saved connection data
        // remains in the original app's preference domain.
        let settings = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        let port = settings.integer(forKey: "port")
        // The helper and the renamer run on this same Mac.  Always use the
        // loopback listener, just like the standalone InfuseRenameDirect app.
        // Going through a LAN / VPN interface can reach a proxy listener that
        // allows PROPFIND but rejects the WebDAV MOVE used for a rename.
        server = "http://127.0.0.1:\(port == 0 ? 5245 : port)/dav/"
        let savedUsername = settings.string(forKey: "lastKnownAdminUsername")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedPassword = settings.string(forKey: "lastKnownAdminPassword")?.trimmingCharacters(in: .whitespacesAndNewlines)
        // The original working InfuseRenameDirect uses the helper's default
        // admin/admin account.  Directory listings can be anonymous, whereas
        // MOVE cannot; never silently fall back to an empty password here.
        username = (savedUsername?.isEmpty == false) ? savedUsername! : "admin"
        password = (savedPassword?.isEmpty == false) ? savedPassword! : "admin"
        DispatchQueue.main.async { [weak self] in self?.connect() }
    }

    var currentSeason: Int { Int(manualSeason.trimmingCharacters(in: .whitespacesAndNewlines)) ?? detectedSeason }
    var seasonLabel: String { manualSeason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "自动识别：第 \(detectedSeason) 季" : "手动指定：第 \(currentSeason) 季（优先使用）" }
    var canRename: Bool { rows.contains { $0.selected } && !showName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var canGoUp: Bool { guard let currentURL, let rootURL else { return false }; return currentURL.standardizedFileURL != rootURL.standardizedFileURL }
    var canGoForward: Bool { !forwardURLs.isEmpty }

    func connect() {
        guard let first = normalizedURL(server) else { status = "WebDAV 地址无效。"; return }
        Task { [weak self] in
            guard let self else { return }
            let candidates = [first]
            // Starting OpenList can take a few seconds. Keep retrying its
            // local listener before showing a failure.
            for attempt in 0..<12 {
                for url in candidates {
                    self.server = url.absoluteString
                    if await self.load(url, connecting: true, reportFailure: attempt == 11) { return }
                }
                self.status = "正在等待 AListHelper 的 WebDAV 服务启动…"
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }
    func goUp() {
        guard !isLoading, let currentURL, canGoUp else { return }
        let parent = currentURL.deletingLastPathComponent()
        Task {
            if await load(parent, connecting: false) {
                forwardURLs.append(currentURL)
            }
        }
    }
    func goForward() {
        guard !isLoading, let next = forwardURLs.last else { return }
        Task {
            if await load(next, connecting: false) {
                forwardURLs.removeLast()
            }
        }
    }
    func open(_ entry: RemoteEntry) {
        guard entry.isDirectory, !isLoading else { return }
        Task {
            if await load(entry.url, connecting: false) {
                // Entering a different folder starts a new navigation branch.
                forwardURLs.removeAll()
            }
        }
    }
    func setCurrentAsShow() { guard let url = currentURL else { return }; let n = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent; if !n.isEmpty && n != "dav" { showName = n; status = "已将当前文件夹设为剧名：\(n)" } }

    private func normalizedURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed), components.scheme != nil, components.host != nil else { return nil }
        if !components.path.hasSuffix("/") { components.path += "/" }
        return components.url
    }

    @discardableResult
    private func load(_ url: URL, connecting: Bool, reportFailure: Bool = true) async -> Bool {
        if scheduleTimer == nil { startScheduler() }
        isLoading = true
        // Do not change currentURL or clear the displayed directory yet.  A
        // WebDAV server can be slow or temporarily reject a directory request;
        // preserving the last successful state gives the user a safe place to
        // retry from instead of an empty, unrecoverable view.
        status = "正在读取：\(url.path.removingPercentEncoding ?? url.path)"
        do {
            let result = try await WebDAV.list(url: url, username: username, password: password)
            let fetched = result
            // 直接用 WebDAV 的 getlastmodified（已验证内核会返回），不再依赖 /api/fs/list
            Self.modifiedTimes = Dictionary(uniqueKeysWithValues: fetched.compactMap { entry in
                guard let date = entry.modified else { return nil }
                return (entry.url.absoluteString, date)
            })
            entries = fetched.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            // 视频按剧集顺序排：S01E01 → S01E02 → … → S02E01，没集号的排最后按名字。
            let videos = entries.filter { !$0.isDirectory && Self.isVideo($0.name) }
                .sorted { lhs, rhs in
                    switch sortMode {
                    case 0:
                        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                    case 1:
                        let a = Self.modifiedTimes[lhs.url.absoluteString] ?? .distantPast
                        let b = Self.modifiedTimes[rhs.url.absoluteString] ?? .distantPast
                        if a != b { return a > b }
                        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                    default: break
                    }
                    let a = Self.episodeKey(lhs.name), b = Self.episodeKey(rhs.name)
                    if a.0 != b.0 { return a.0 < b.0 }
                    if a.1 != b.1 { return a.1 < b.1 }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            detectedSeason = Self.season(from: url)
            // Some providers keep a whole season in one folder but retain S02E01
            // in every filename.  Use that only when the folder supplied no season.
            if detectedSeason == 1, let firstVideo = videos.first, let seasonInName = Self.season(fromFileName: firstVideo.name) { detectedSeason = seasonInName }
            if connecting {
                connected = true
                rootURL = url
                forwardURLs.removeAll()
            }
            if let key = currentURL?.absoluteString { sortByFolder[key] = sortMode }
            let previousKey = currentURL?.absoluteString
            let previousTitle = showName
            let newKey = url.absoluteString
            if let previousKey, previousKey != newKey {
                rulesByFolder[previousKey] = seasonRules
            }
            if let saved = sortByFolder[url.absoluteString] { sortMode = saved }
            currentURL = url
            // The title is the first real folder below “夸克”, not the current
            // season folder.  A different root means a different show: replace
            // the old title even if a manual season was used for that old show.
            // Within the same root, an edited show title is left untouched.
            // 先把上一个目录的手写剧名记下来，再决定这一层用什么剧名。
            if let previousKey, previousKey != newKey {
                let computed = Self.showName(from: URL(string: previousKey) ?? url) ?? ""
                let trimmed = previousTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && trimmed != computed {
                    manualTitles[previousKey] = trimmed
                } else {
                    manualTitles.removeValue(forKey: previousKey)
                }
            }
            let inherited = Self.nearestManualTitle(for: url, manualTitles: manualTitles)
            let computed = Self.showName(from: url) ?? ""
            let newTitle = inherited.isEmpty ? computed : inherited
            if newTitle != automaticShowRoot || showName.isEmpty {
                automaticShowRoot = newTitle
                showName = newTitle
                manualSeason = ""
            }
            rows = videos.enumerated().map { index, entry in
                RenameRow(entry: entry, proposed: makeName(entry.name, number: Self.episodeNumber(entry.name) ?? (index + 1), index: index + 1))
            }
            if previousKey != newKey {
                seasonRules = rulesByFolder[newKey] ?? []
                refreshNames()
            }
            if videos.isEmpty { seasonRules = [] }
            status = videos.isEmpty ? "当前文件夹没有视频文件。" : "已读取 \(videos.count) 个视频；右侧仅显示当前文件夹。"
            isLoading = false
            return true
        } catch {
            if reportFailure { status = "读取失败：\(error.localizedDescription)" }
        }
        isLoading = false
        return false
    }

    /// 沿着上级目录找最近一个手写过剧名的目录。
    static func nearestManualTitle(for url: URL, manualTitles: [String: String]) -> String {
        var current = url.deletingLastPathComponent()
        for _ in 0..<12 {
            let key = current.absoluteString
            if key.isEmpty || key == current.deletingLastPathComponent().absoluteString { break }
            if let title = manualTitles[key], !title.isEmpty { return title }
            if current.pathComponents.count <= 1 { break }
            current = current.deletingLastPathComponent()
        }
        return ""
    }

    /// 切换排序后重排视频并重算预览名。
    func resortAndRename() {
        let videos = rows.map(\.entry)
        let sorted = videos.sorted { lhs, rhs in
            switch sortMode {
            case 0: return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case 1:
                let a = Self.modifiedTimes[lhs.url.absoluteString] ?? .distantPast
                let b = Self.modifiedTimes[rhs.url.absoluteString] ?? .distantPast
                if a != b { return a > b }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            default:
                let a = Self.episodeKey(lhs.name), b = Self.episodeKey(rhs.name)
                if a.0 != b.0 { return a.0 < b.0 }
                if a.1 != b.1 { return a.1 < b.1 }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        // 左侧列表也按同一规则重排（文件夹仍在前）
        entries = entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            switch sortMode {
            case 0: return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case 1:
                let a = Self.modifiedTimes[lhs.url.absoluteString] ?? .distantPast
                let b = Self.modifiedTimes[rhs.url.absoluteString] ?? .distantPast
                if a != b { return a > b }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            default:
                let a = Self.episodeKey(lhs.name), b = Self.episodeKey(rhs.name)
                if a.0 != b.0 { return a.0 < b.0 }
                if a.1 != b.1 { return a.1 < b.1 }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        let selected = Dictionary(uniqueKeysWithValues: rows.map { ($0.entry.id, $0.selected) })
        rows = sorted.map { RenameRow(entry: $0, selected: selected[$0.id] ?? true, proposed: "") }
        refreshNames()
    }

    /// 左侧列表用：按当前排序实时计算，避免只改数组却没触发刷新。
    var sortedEntries: [RemoteEntry] {
        let folders = entries.filter { $0.isDirectory }
        let files = entries.filter { !$0.isDirectory }
        return sortItems(folders, by: sortMode) + sortItems(files, by: sortMode)
    }

    private func sortItems(_ items: [RemoteEntry], by mode: Int) -> [RemoteEntry] {
        switch mode {
        case 0:
            return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case 1:
            return items.sorted {
                let a = $0.modified ?? .distantPast
                let b = $1.modified ?? .distantPast
                if a != b { return a > b }          // 新的在前
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        default:
            // 剧集顺序：文件夹名里带季/集数字的按数字排（第10季 → 10、S02 → 2），其余按名字
            return items.sorted { lhs, rhs in
                let a = Self.folderNumber(lhs.name), b = Self.folderNumber(rhs.name)
                if a != b { return a < b }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }

    /// 从文件夹名里取一个用于排序的数字（第10季→10、S02→2、02→2），取不到给 Int.max。
    static func folderNumber(_ name: String) -> Int {
        if let n = seasonNumberInName(name) { return n }
        return Int.max
    }

    func refreshNames() {
        for i in rows.indices {
            rows[i].proposed = makeName(rows[i].entry.name, number: Self.episodeNumber(rows[i].entry.name) ?? (i + 1), index: i + 1)
        }
    }

    /// 按“当前文件夹里第几个视频”匹配季，没匹配到就用默认季。
    func season(forPosition position: Int) -> Int {
        for rule in seasonRules {
            guard let start = Int(rule.start), let end = Int(rule.end), let season = Int(rule.season),
                  start > 0, end >= start, season > 0 else { continue }
            if position >= start && position <= end { return season }
        }
        return currentSeason
    }

    private func makeName(_ original: String, number: Int, index: Int) -> String {
        let ext = (original as NSString).pathExtension
        let base = showName.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = String(format: "s%de%02d", season(forPosition: index), number)
        return ext.isEmpty ? "\(base)\(s)" : "\(base)\(s).\(ext)"
    }
    /// 定时执行统一交给全局 TimedScheduler（不依赖窗口是否打开）。
    /// 这里不再起第二个定时器，避免同一时间点被两套逻辑重复执行。
    func startScheduler() {
        TimedScheduler.shared.start()
    }

    /// 新增时间点：不绑定文件夹 → 默认定时点，跑根目录下一层（每个子文件夹=一部剧）
    func addSchedule() {
        // 界面上不再有时间选择器：自动找一个还没被占用的时间点
        // 从当前时间往后找整点（30 分），找到第一个空位
        let cal = Calendar.current
        let now = Date()
        let startHour = cal.component(.hour, from: now)
        let startMinute = cal.component(.minute, from: now)
        let taken = Set(timedSchedules.map { "\($0.hour)-\($0.minute)" })

        var chosen: (h: Int, m: Int)? = nil
        // 先试下一个半点（30分），再试整点
        for step in 0...(48) {
            let total = startHour * 60 + startMinute + step * 30
            let h = (total / 60) % 24
            let m = total % 60
            if !taken.contains("\(h)-\(m)"), m == 0 || m == 30 {
                chosen = (h, m); break
            }
        }
        let h = chosen?.h ?? startHour
        let m = chosen?.m ?? 30
        timedSchedules.append(TimedRename.Schedule(hour: h, minute: m, folders: [], isFolderBound: false))
        timedSchedules.sort { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
        TimedRename.save(timedSchedules)
        scheduleStatus = String(format: "已添加 %02d:%02d（可在下方改时间）", h, m)
    }

    /// 右键指定文件夹后新增时间点：文件夹的**下一层**才是剧名/片名。
    /// 支持一次选多个文件夹；同时指定用剧集规则还是电影规则。
    func addSchedule(folders: [String], mode: TimedRename.RenameMode, hour: Int? = nil, minute: Int? = nil) {
        // 同上：自动选一个空闲的整点/半点
        let cal = Calendar.current
        let now = Date()
        let startHour = cal.component(.hour, from: now)
        let startMinute = cal.component(.minute, from: now)
        let taken = Set(timedSchedules.map { "\($0.hour)-\($0.minute)" })
        var chosen: (h: Int, m: Int)? = nil
        for step in 0...(48) {
            let total = startHour * 60 + startMinute + step * 30
            let h = (total / 60) % 24
            let m = total % 60
            if !taken.contains("\(h)-\(m)"), m == 0 || m == 30 { chosen = (h, m); break }
        }
        let h = hour ?? chosen?.h ?? startHour
        let m = minute ?? chosen?.m ?? 30
        var sch = TimedRename.Schedule(hour: h, minute: m, folders: folders, isFolderBound: true)
        sch.mode = mode.rawValue
        // 每个文件夹各自记自己的模式：同一个时间点可以既有剧集又有电影
        sch.folderModes = Dictionary(uniqueKeysWithValues: folders.map { ($0, mode.rawValue) })
        timedSchedules.append(sch)
        timedSchedules.sort { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
        TimedRename.save(timedSchedules)
        // 选过的文件夹也写进「改名根目录」，下次直接可用（可多选）
        var roots = TimedRename.loadRoots()
        for f in folders where !roots.contains(f) { roots.append(f) }
        TimedRename.saveRoots(roots)
        let shown = folders.count == 1 ? folders[0] : "\(folders.count) 个文件夹"
        scheduleStatus = String(format: "已添加 %02d:%02d → %@（%@，可在下方改时间）", h, m, shown, mode.title)
    }

    func updateSchedule(_ id: UUID, date: Date) {
        let cal = Calendar.current
        guard let i = timedSchedules.firstIndex(where: { $0.id == id }) else { return }
        timedSchedules[i].hour = cal.component(.hour, from: date)
        timedSchedules[i].minute = cal.component(.minute, from: date)
        TimedRename.save(timedSchedules)
    }

    func davPath(of entry: RemoteEntry) -> String {
        var p = entry.url.path.removingPercentEncoding ?? entry.url.path
        if p.hasPrefix("/dav") { p.removeFirst(4) }
        return p
    }

    func assignFolder(_ path: String, to scheduleIDs: [UUID]) {
        for i in timedSchedules.indices where scheduleIDs.contains(timedSchedules[i].id) {
            // 指定文件夹优先：先去掉默认根目录
            timedSchedules[i].folders.removeAll { $0 == timedRoot }
            if !timedSchedules[i].folders.contains(path) { timedSchedules[i].folders.append(path) }
            timedSchedules[i].isFolderBound = true
        }
        TimedRename.save(timedSchedules)
        scheduleStatus = "已加入定时：\(path)"
    }

    /// 右键选定文件夹 + 模式：模式和文件夹一起落到指定时间点（可单选，也可全选）。
    func assignFolder(_ path: String, to scheduleIDs: [UUID], mode: TimedRename.RenameMode) {
        let ids = Set(scheduleIDs)
        var times: [String] = []
        for i in timedSchedules.indices where ids.contains(timedSchedules[i].id) {
            timedSchedules[i].folders.removeAll { $0 == timedRoot }
            if !timedSchedules[i].folders.contains(path) { timedSchedules[i].folders.append(path) }
            timedSchedules[i].isFolderBound = true
            // 只改这个文件夹的模式，不动这个时间点上别的文件夹
            var modes = timedSchedules[i].folderModes ?? [:]
            modes[path] = mode.rawValue
            timedSchedules[i].folderModes = modes
            if timedSchedules[i].folders.count == 1 { timedSchedules[i].mode = mode.rawValue }
            times.append(String(format: "%02d:%02d", timedSchedules[i].hour, timedSchedules[i].minute))
        }
        guard !times.isEmpty else { return }
        TimedRename.save(timedSchedules)
        let when = times.count == 1 ? times[0] : "全部 \(times.count) 个时间点（\(times.joined(separator: " "))）"
        scheduleStatus = "已设定 \(when) · \(mode.title)：\(path)"
    }

    func updateSchedule(_ id: UUID, text: String) {
        let parts = text.split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]), (0...23).contains(h), (0...59).contains(m) else { return }
        guard let i = timedSchedules.firstIndex(where: { $0.id == id }) else { return }
        timedSchedules[i].hour = h
        timedSchedules[i].minute = m
        TimedRename.save(timedSchedules)
    }

    func addBarkKey() {
        let k = barkInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !barkKeys.contains(where: { $0.key == k }) else { barkInput = ""; return }
        barkKeys.append(TimedRename.BarkKey(key: k))
        TimedRename.saveBarkKeys(barkKeys)
        barkInput = ""
    }

    func removeBarkKey(_ id: UUID) {
        barkKeys.removeAll { $0.id == id }
        TimedRename.saveBarkKeys(barkKeys)
    }

    func removeSchedule(_ id: UUID) {
        timedSchedules.removeAll { $0.id == id }
        TimedRename.save(timedSchedules)
    }

    func saveTimedRoot(_ text: String) {
        timedRoot = text
        // 只写新列表，不再写旧键 timedRootPath（旧键会导致废弃目录复活）
        var roots = TimedRename.loadRoots().filter { $0 != timedRoot }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { roots.append(t) }
        TimedRename.saveRoots(roots)
    }

    /// 从「改名根目录」里移除一项：同时把它从所有定时点里摘掉，
    /// 保存到 UserDefaults，避免旧目录一直挂在列表里（之前的 bug：只加不删）。
    func removeRoot(_ path: String) {
        var roots = TimedRename.loadRoots()
        roots.removeAll { $0 == path }
        TimedRename.saveRoots(roots)
        for i in timedSchedules.indices {
            timedSchedules[i].folders.removeAll { $0 == path }
            if timedSchedules[i].folders.isEmpty { timedSchedules[i].isFolderBound = false }
        }
        TimedRename.save(timedSchedules)
        if timedRoot == path { saveTimedRoot("") }
        scheduleStatus = "已移除根目录：\(path)"
    }

    /// 根目录列表：只来自 TimedRename.loadRoots()（已过滤废弃路径），
    /// 不再回退到定时点里的文件夹，避免删掉之后又被定时点带回来。
    var renameRoots: [String] {
        var seen = Set<String>()
        return TimedRename.loadRoots().filter { r in
            guard !r.isEmpty, !seen.contains(r) else { return false }
            seen.insert(r); return true
        }
    }

    func importArchives() {
        guard let dir = currentURL else { status = "先进入一个文件夹"; return }
        let show = AppModel.cleanShowFallback(dir.lastPathComponent.removingPercentEncoding ?? dir.lastPathComponent)
        let season = AppModel.seasonNumberInName(dir.lastPathComponent.removingPercentEncoding ?? "") ?? max(1, AppModel.season(from: dir))
        status = "开始处理压缩包…"
        Task { @MainActor in
            let r = await ArchiveImport.run(dirURL: dir, show: show, season: max(1, season),
                                            username: username, password: password, deleteZip: false) { msg in
                self.status = msg
            }
            self.status = r
            if await self.load(dir, connecting: false, reportFailure: false) { self.renameSelected() }
        }
    }

    static func cleanShowFallback(_ raw: String) -> String { TimedRename.cleanShow(raw) }

    func renameSelected() {
        guard canRename else { return }
        refreshNames()
        let targets = rows.indices.filter { rows[$0].selected }
        Task {
            guard let first = targets.first else { return }
            let token: String
            do {
                // OpenList's native API calls the storage driver's Rename
                // operation directly.  WebDAV MOVE performs a rollback-copy
                // transaction and locks OpenList's metadata database for
                // large Quark videos.
                token = try await OpenListAPI.login(for: rows[first].entry.url, username: username, password: password)
            } catch {
                for i in targets { rows[i].state = "失败：\(error.localizedDescription)" }
                status = "无法连接 OpenList 改名服务。"
                return
            }
            for i in targets {
                do { try await OpenListAPI.rename(rows[i].entry.url, toName: rows[i].proposed, token: token); rows[i].state = "已完成" }
                catch { rows[i].state = "失败：\(error.localizedDescription)" }
            }
            status = "重命名完成。"
            await renameSeasonFolders(token: token)
            await renameCurrentFolderIfNeeded(token: token)
        }
    }
    /// 手动改名：把季文件夹改成 s01 / s02（识别出第几季就改成 sNN）。
    private func renameSeasonFolders(token: String) async {
        guard let folder = currentURL else { return }
        var notes: [String] = []
        // 当前这一层里的季文件夹
        for entry in sortedEntries where entry.isDirectory {
            guard let season = Self.manualSeasonNumberInName(entry.name) else { continue }
            let target = String(format: "s%02d", season)
            guard entry.name != target else { continue }
            if (try? await OpenListAPI.rename(entry.url, toName: target, token: token)) != nil {
                notes.append("\(entry.name) → \(target)")
            }
        }
        // 自己就是季文件夹（在 绝命毒师2 里面改名 → 这个文件夹改成 s02）
        let own = folder.lastPathComponent.removingPercentEncoding ?? folder.lastPathComponent
        if let season = Self.manualSeasonNumberInName(own) {
            let target = String(format: "s%02d", season)
            if own != target, (try? await OpenListAPI.rename(folder, toName: target, token: token)) != nil {
                notes.append("\(own) → \(target)")
            }
        }
        if !notes.isEmpty { status += "；季文件夹：" + notes.joined(separator: "、") }
    }

    /// 视频改完后，把**剧名文件夹**（挂载下一层，不是当前这一级）改成手写的剧名。
    private func renameCurrentFolderIfNeeded(token: String) async {
        guard renameFolderToo, let folder = currentURL else { return }
        let target = Self.showFolderURL(for: folder) ?? folder
        let newName = showName.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldName = target.lastPathComponent.removingPercentEncoding ?? target.lastPathComponent
        guard !newName.isEmpty, newName != oldName else { return }
        do {
            try await OpenListAPI.rename(target, toName: newName, token: token)
            status = "重命名完成；剧名文件夹（\(oldName)）已改成「\(newName)」，已退回上一级。"
            // 目录改名后当前路径失效，退回改名文件夹的上一级，否则再点文件就是 404
            let parent = target.deletingLastPathComponent()
            _ = await load(parent, connecting: false, reportFailure: false)
        } catch {
            status = "视频已改名，但文件夹改名失败：\(error.localizedDescription)"
        }
    }

    static func isVideo(_ name: String) -> Bool { ["mp4", "mkv", "avi", "mov", "m4v", "ts", "wmv", "flv"].contains((name as NSString).pathExtension.lowercased()) }
    /// (季, 集)；没有集号的返回 (Int.max, Int.max)。
    /// 目录里各文件的修改时间（WebDAV getlastmodified）
    nonisolated(unsafe) static var modifiedTimes: [String: Date] = [:]

    static func episodeKey(_ name: String) -> (Int, Int) {
        let stem = (name as NSString).deletingPathExtension
        let pattern = "(?i)s\\s*0*(\\d{1,4})\\s*e\\s*0*(\\d{1,4})"
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let s = Range(match.range(at: 1), in: stem),
           let e = Range(match.range(at: 2), in: stem),
           let season = Int(stem[s]), let episode = Int(stem[e]) {
            return (season, episode)
        }
        if let episode = episodeNumber(name) { return (1, episode) }
        return (Int.max, Int.max)
    }

    /// 形如 1900~2099 的数字是年份，不能当集号
    static func isYearLike(_ n: Int) -> Bool { n >= 1900 && n <= 2099 }

    static func episodeNumber(_ name: String) -> Int? {
        let stem = (name as NSString).deletingPathExtension
        // 先摘掉开头的年份，避免「2015.EP01...」把 2015 当集号
        // （狐妖小红娘那种 2015.EP01.WEB-DL.4K... 的命名）
        var work = stem
        if let r = work.range(of: "^(19|20)\\d{2}[._\\-\\s]+", options: .regularExpression) {
            work.removeSubrange(r)
        }
        // Prefer real episode notation.  This avoids mistaking quality / codec
        // numbers such as 2160p or H.265 for an episode number.
        let patterns = [
            "(?i)(?:s\\d{1,3}\\s*e|\\be|episode\\s*)0*(\\d{1,4})\\b",
            "(?i)\\bEP?\\s*0*(\\d{1,4})\\b",          // EP01 / E01 / 第01话
            "第\\s*0*(\\d{1,4})\\s*集",
            // 「数字 + 繁/简/国/粤/字」字幕标记：`11繁.mp4` = 第 11 集、`繁2.mkv` = 第 2 集。
            // 用户原话：「繁1就是第一集，繁2就是第二集」。数字才是集号，繁/简是字幕标记。
            // 放在开头数字规则之前：`11繁` 数字后紧跟汉字，普通规则认不出。
            "(?:^|[\\s\\[【(（_\\-])0*(\\d{1,4})\\s*[繁简国粤字]",
            "^[繁简国粤字]体?\\s*0*(\\d{1,4})(?!\\d)",
            // 「177 4K.mp4」「178 重制.mp4」「135 .mp4」：开头数字 + 空格/点
            "^0*(\\d{1,4})\\s*[.\\s]",
            // 「044.  2024-02-13 - 4K」：开头数字 + 点
            "^0*(\\d{1,4})\\.",
            "(?:^|[-_ ])0*(\\d{1,4})$",
            "^0*(\\d{1,4})$"
        ]
        for (idx, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: work, range: NSRange(work.startIndex..., in: work)),
                  let range = Range(match.range(at: 1), in: work),
                  let episode = Int(work[range]) else { continue }
            // 前三条是明确的集号写法（SxxExx / Exx / EPxx / 第x集），可信；
            // 后面靠"开头数字"猜的，年份一律不认，继续试下一条
            if idx >= 3 && isYearLike(episode) { continue }
            return episode
        }
        return nil
    }
    static func season(fromFileName name: String) -> Int? {
        let stem = (name as NSString).deletingPathExtension
        guard let regex = try? NSRegularExpression(pattern: "(?i)\\bs0*(\\d{1,3})\\s*e\\d"), let match = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)), let range = Range(match.range(at: 1), in: stem) else { return nil }
        return Int(stem[range])
    }
    /// 路径：/dav（WebDAV 端点）/ 挂载路径 / 剧名 / 子文件夹…
    /// 前两层都不是剧名，跳过；剩下的第一个（跳过季文件夹）就是剧名。
    static func folderNames(_ url: URL) -> [String] {
        var names = url.pathComponents.compactMap { $0.removingPercentEncoding }.filter { $0 != "/" }
        if let index = names.firstIndex(where: { $0.lowercased() == "dav" }) {
            names = Array(names[(index + 1)...])
            if !names.isEmpty { names.removeFirst() }   // 挂载路径
        }
        return names
    }

    /// 手动改名：剧名 = **挂载路径（夸克/kauke）下面那一层**，里面的子文件夹全都是季。
    /// 唯一例外：那一层是「剧集 / 电影 / 动漫 / TV」这种分类目录时，往下取一层。
    static func showName(from url: URL) -> String? {
        let names = folderNames(url)
        guard let first = names.first else { return nil }
        var index = 0
        if isCategoryFolderName(first), names.count > 1 { index = 1 }
        let raw = names[index]
        let cleaned = ManualOrganize.cleanShowBase(raw)
        return cleaned.isEmpty ? raw : cleaned
    }

    /// 「剧集 / 电影 / 动漫 / TV」这种是分类目录，不是剧名。
    static func isCategoryFolderName(_ raw: String) -> Bool {
        let exact = ["剧集", "电视剧", "电影", "动漫", "动画", "综艺", "纪录片",
                     "tv", "tvshows", "shows", "series", "movie", "movies", "anime"]
        return exact.contains(raw.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// 手动改名专用：剧名文件夹永远在挂载下一层（分类目录例外）。
    static func showFolderURL(for url: URL) -> URL? {
        let parts = url.pathComponents
        guard let davIndex = parts.firstIndex(where: { $0.lowercased() == "dav" }),
              parts.count > davIndex + 2 else { return nil }
        var showIndex = davIndex + 2
        if showIndex < parts.count - 1 {
            let name = parts[showIndex].removingPercentEncoding ?? parts[showIndex]
            if isCategoryFolderName(name) { showIndex += 1 }
        }
        var result = url
        while result.pathComponents.count > showIndex + 1 {
            let parent = result.deletingLastPathComponent()
            if parent.path == result.path { break }
            result = parent
        }
        return result
    }

    /// 手动改名专用：子文件夹里「剧名+数字」也算季（绝命毒师2 → 第 2 季）。
    /// 定时改名 / 巡检用的是 seasonNumberInName，不带这一条。
    static func manualSeasonNumberInName(_ raw: String) -> Int? {
        if let v = seasonNumberInName(raw) { return v }
        let text = raw.trimmingCharacters(in: .whitespaces)
        if let re = try? NSRegularExpression(pattern: #"^(.+?)\s*(\d{1,2})$"#),
           let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(m.range(at: 1), in: text), let r2 = Range(m.range(at: 2), in: text),
           let v = Int(text[r2]), v >= 1, v <= 30 {
            let prefix = String(text[r1]).trimmingCharacters(in: .whitespaces)
            let noise = ["1080", "2160", "720", "480", "576", "265", "264"]
            if prefix.contains(where: { $0.isLetter }), !prefix.lowercased().hasSuffix("p"),
               !noise.contains(String(v)) { return v }
        }
        if let re = try? NSRegularExpression(pattern: #"^(.+?)\s*([一二三四五六七八九十]{1,2})$"#),
           let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(m.range(at: 1), in: text), let r2 = Range(m.range(at: 2), in: text),
           let v = chineseNumber(String(text[r2])), v >= 1, v <= 30,
           String(text[r1]).contains(where: { $0.isLetter }) { return v }
        return nil
    }

    /// s02 / S02 更新中 / season 2 / 第二季 / 2季 / 纯数字 / 中文数字 / 第1~5季。
    /// 判断字符串是否表示"季"（而不是集数范围）
    /// 规则：S02 / Season 2 / 第2部 / 第2季 / 第二季 算季；
    ///       1-99（集数范围）、纯数字 05（集数）都不算季。
    static func seasonNumberInName(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let name = trimmed.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? trimmed

        // 0) 区间写法：「第1~5季」「第5-10季」「第1～5季」取【第一个】数字
        //    （里面的视频没单独写季时，统一按文件夹的第一个季算）
        if let regex = try? NSRegularExpression(pattern: "第\\s*0*(\\d{1,3})\\s*[~\\-～—至到]\\s*0*(\\d{1,3})\\s*季"),
           let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let range = Range(match.range(at: 1), in: name),
           let value = Int(name[range]), value > 0, value <= 99 {
            return value
        }

        // 1) 明确的季标记
        let patterns = [
            "(?i)\\bS(\\d{1,3})(?!\\d)",                 // S02
            "(?i)\\bSEASON\\s*0*(\\d{1,3})(?!\\d)",     // Season 2
            "第\\s*0*(\\d{1,3})\\s*部",                    // 第2部
            "第\\s*0*(\\d{1,3})\\s*季",                    // 第2季
            "0*(\\d{1,3})\\s*季"                             // 2季
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
                  let range = Range(match.range(at: 1), in: name),
                  let value = Int(name[range]), value > 0, value <= 99 else { continue }
            return value
        }
        // 2) 中文数字：第二季 / 第二部
        if name.contains("季") || name.contains("部") {
            let chinese = name.replacingOccurrences(of: "第", with: "")
                .replacingOccurrences(of: "季", with: "")
                .replacingOccurrences(of: "部", with: "")
                .trimmingCharacters(in: .whitespaces)
            if let value = chineseNumber(chinese), value > 0, value <= 99 { return value }
        }
        // 3) 纯数字 / 1-99 这类集数范围：不算季
        return nil
    }

    static func chineseNumber(_ text: String) -> Int? {
        let digits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
                                        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        let units: [Character: Int] = ["十": 10, "百": 100, "千": 1000]
        var total = 0, current = 0, seen = false
        for char in text {
            if let digit = digits[char] { current = digit; seen = true }
            else if let unit = units[char] {
                if unit == 10 && current == 0 { current = 1 }
                total += current * unit; current = 0; seen = true
            } else { return nil }
        }
        return seen ? total + current : nil
    }

    static func season(from url: URL) -> Int {
        for name in folderNames(url).reversed() {
            if let number = manualSeasonNumberInName(name) { return number }
        }
        return 1
    }
}

enum OpenListAPI {
    private struct LoginResponse: Decodable {
        struct Data: Decodable { let token: String }
        let code: Int
        let message: String
        let data: Data?
    }

    private struct Result: Decodable {
        let code: Int
        let message: String
    }

    /// 用 OpenList 自己的 /api/fs/list 取每个文件的修改时间（WebDAV 的 getlastmodified 可能为空）。
    static func modifiedTimes(for davURL: URL, username: String, password: String) async -> [String: Date] {
        guard var path = davURL.path.removingPercentEncoding.map({ String($0) }) else { return [:] }
        if path.hasPrefix("/dav") { path = String(path.dropFirst(4)) }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }   // OpenList 不接受末尾斜杠
        if path.isEmpty { path = "/" }
        guard let token = try? await login(for: davURL, username: username, password: password) else { return [:] }
        var request = URLRequest(url: URL(string: "\(davURL.scheme ?? "http")://\(davURL.host ?? "127.0.0.1"):\(davURL.port ?? 80)/api/fs/list")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "password": "", "page": 1, "per_page": 0, "refresh": false])
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let content = payload["content"] as? [[String: Any]] else { return [:] }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var result: [String: Date] = [:]
        for item in content {
            guard let name = item["name"] as? String, var text = item["modified"] as? String else { continue }
            // OpenList 有时给 6 位小数（2026-10-26T04:36:02.462896+08:00），
            // ISO8601 只吃 3 位，先截断再解析。
            // 小数位可能 2~6 位不等（.79 / .462896），统一补/截成 3 位再解析
            if let range = text.range(of: #"\.(\d+)"#, options: .regularExpression) {
                var digits = String(text[range].dropFirst())
                if digits.count > 3 { digits = String(digits.prefix(3)) }
                while digits.count < 3 { digits += "0" }
                text.replaceSubrange(range, with: "." + digits)
            }
            if let date = iso.date(from: text) { result[name] = date }
            else {
                iso.formatOptions = [.withInternetDateTime]
                if let date = iso.date(from: text) { result[name] = date }
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            }
        }
        return result
    }

    static func login(for fileURL: URL, username: String, password: String) async throws -> String {
        let url = try endpoint(for: fileURL, path: "/api/auth/login")
        let body = try JSONSerialization.data(withJSONObject: ["username": username, "password": password])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let decoded = try? JSONDecoder().decode(LoginResponse.self, from: data), decoded.code == 200, let token = decoded.data?.token, !token.isEmpty else {
            throw NSError(domain: "OpenList", code: (response as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "OpenList 登录失败"])
        }
        return token
    }

    static func remove(_ fileURL: URL, token: String) async throws {
        let url = try endpoint(for: fileURL, path: "/api/fs/remove")
        let target = try storagePath(from: fileURL)
        let dir = (target as NSString).deletingLastPathComponent
        let name = (target as NSString).lastPathComponent
        let body = try JSONSerialization.data(withJSONObject: ["dir": dir, "names": [name]])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "OpenList", code: (response as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "OpenList 删除请求失败"])
        }
    }

    static func rename(_ fileURL: URL, toName: String, token: String) async throws {
        let url = try endpoint(for: fileURL, path: "/api/fs/rename")
        let sourcePath = try storagePath(from: fileURL)
        let body = try JSONSerialization.data(withJSONObject: ["path": sourcePath, "name": toName])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let decoded = try? JSONDecoder().decode(Result.self, from: data) else {
            throw NSError(domain: "OpenList", code: (response as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "OpenList 改名请求失败"])
        }
        guard decoded.code == 200 else {
            throw NSError(domain: "OpenList", code: decoded.code, userInfo: [NSLocalizedDescriptionKey: decoded.message])
        }
    }

    private static func endpoint(for fileURL: URL, path: String) throws -> URL {
        // 不能直接改 URLComponents.path：它会把 davURL 里已经编码好的百分号再编码一次，
        // 拼出来的地址根本连不上（「无法连接服务器」）。这里只用 scheme/host/port 重拼。
        let host = fileURL.host ?? "127.0.0.1"
        let port = fileURL.port.map { ":\($0)" } ?? ""
        let scheme = fileURL.scheme ?? "http"
        guard let url = URL(string: "\(scheme)://\(host)\(port)\(path)") else {
            throw NSError(domain: "OpenList", code: -1, userInfo: [NSLocalizedDescriptionKey: "OpenList 地址无效：\(scheme)://\(host)\(port)\(path)"])
        }
        return url
    }

    /// 移动文件/目录（夸克内部搬家，不重新上传）。
    /// WebDAV 的 MOVE 对几 GB 的远程文件会一直挂着直到超时，
    /// 而 OpenList 自己的 /api/fs/move 是异步任务、秒级返回，所以统一走这个。
    /// 「先改名 → 再移动 → 再改名」：夸克/A-OpenList 对「跨目录 + 同时改名」的支持很不稳定，
    /// 实测带 rename 的 move 一直报 403 "file exists"。拆成三步就稳定了：
    /// 源目录里先改成临时名（避免和根目录同名文件撞车）→ 挪到目标目录 → 在目标目录改成正式名。
    static func moveAndRename(_ fileURL: URL, to dirURL: URL, newName: String, showName: String = "", token: String) async throws {
        // 夸克/OpenList 的 move 一旦「跨目录 + 同时改名」就报 403 file exists，
        // 必须拆成三步。临时名保留原扩展名，并且带原名，出问题也能还原。
        let stem = ((fileURL.path.removingPercentEncoding ?? fileURL.path) as NSString).lastPathComponent
        // 临时名：有集号就用「剧名 s01eNN-非标准扩展名」，解压/改名逻辑一看到扩展名不是视频就会跳过；
        // 认不出集号的就用原名的点号变体（保留原名，绝不会出现 .alc_tmp_ 这种垃圾名）。
        var tmpName = stem
        if let ep = TimedRename.episodeNumber(from: stem) {
            let suffix = stem.contains("4K") || stem.lowercased().contains("2160p") ? "-4K" : ""
            tmpName = String(format: "%@ s%02de%02d%@.zip.tmp", showName, 1, ep, suffix)
        } else if stem.hasPrefix(".") {
            tmpName = "_" + stem.dropFirst()
        }
        if tmpName != stem, !((try? await rename(fileURL, toName: tmpName, token: token)) != nil) {
            tmpName = stem
        }
        let moved = dirURL.appendingPathComponent(tmpName)
        var inTarget = false
        do {
            try await move(moved, to: dirURL, newName: nil, token: token)
            inTarget = true
            try await rename(moved, toName: newName, token: token)
        } catch {
            // 失败了就还原名字，绝不在网盘里留 .alc_tmp_xxx 这种垃圾名
            if inTarget {
                _ = try? await rename(moved, toName: stem, token: token)
            } else {
                let back = fileURL.deletingLastPathComponent().appendingPathComponent(stem)
                _ = try? await rename(moved, toName: stem, token: token)
                _ = back
            }
            throw error
        }
    }

    /// 批量移动（同一个源目录，一次请求），比逐个挪快很多。
    static func moveBatch(_ names: [String], from srcDir: URL, to dstDir: URL,
                          renames: [String: String] = [:], token: String) async throws {
        guard !names.isEmpty else { return }
        let url = try endpoint(for: srcDir, path: "/api/fs/move")
        let src = try storagePath(from: srcDir)
        let dst = try storagePath(from: dstDir)
        var body: [String: Any] = ["src_dir": src, "dst_dir": dst, "names": names, "overwrite": false]
        if !renames.isEmpty { body["rename"] = renames }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "OpenList", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "OpenList 移动请求失败"])
        }
        if let decoded = try? JSONDecoder().decode(Result.self, from: data), decoded.code != 200 {
            throw NSError(domain: "OpenList", code: decoded.code, userInfo: [NSLocalizedDescriptionKey: decoded.message])
        }
    }

    static func move(_ fileURL: URL, to dirURL: URL, newName: String? = nil, token: String) async throws {
        let url = try endpoint(for: fileURL, path: "/api/fs/move")
        let src = try storagePath(from: fileURL)
        let srcDir = (src as NSString).deletingLastPathComponent
        let name = (src as NSString).lastPathComponent
        let dstDir = try storagePath(from: dirURL)
        var body: [String: Any] = ["src_dir": srcDir, "dst_dir": dstDir, "names": [name], "overwrite": false]
        if let newName, newName != name { body["rename"] = [name: newName] }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "OpenList", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "OpenList 移动请求失败"])
        }
        if let decoded = try? JSONDecoder().decode(Result.self, from: data), decoded.code != 200 {
            throw NSError(domain: "OpenList", code: decoded.code, userInfo: [NSLocalizedDescriptionKey: decoded.message])
        }
        _ = text
    }

    /// 删除文件/目录（走 OpenList，可靠且快）。
    static func delete(_ fileURL: URL, token: String) async -> Bool {
        (try? await remove(fileURL, token: token)) != nil
    }

    /// 列目录并区分文件/文件夹（实时，不吃 WebDAV 缓存）。
    struct Entry { let name: String; let isDir: Bool }
    static func listDetailed(_ dirURL: URL, token: String) async -> [Entry] {
        // 注意：davURL.path 是「百分号编码」的（中文全是 %E9…），必须先解码，
        // 否则 OpenList 收到 /kauke/%E5%89%A7… 这种路径会当成不存在、返回空目录。
        let decoded = dirURL.path.removingPercentEncoding ?? dirURL.path
        guard let url = try? endpoint(for: dirURL, path: "/api/fs/list") else { return [] }
        var path = decoded
        if path.hasPrefix("/dav") { path = String(path.dropFirst(4)) }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty else { return [] }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "password": "", "page": 1, "per_page": 0, "refresh": true])
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any] else { return [] }
        let content = payload["content"] as? [[String: Any]] ?? []
        return content.compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            return Entry(name: name, isDir: (item["is_dir"] as? Bool) ?? false)
        }
    }

    /// 列出目录（OpenList /api/fs/list，比 WebDAV PROPFIND 快得多）。
    static func listNames(_ dirURL: URL, token: String) async -> [String] {
        return await listDetailed(dirURL, token: token).map(\.name)
    }

    private static func legacyListNames(_ dirURL: URL, token: String) async -> [String] {
        guard let url = try? endpoint(for: dirURL, path: "/api/fs/list"),
              let path = try? storagePath(from: dirURL) else { return [] }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "password": "", "page": 1, "per_page": 0, "refresh": false])
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let content = payload["content"] as? [[String: Any]] else { return [] }
        return content.compactMap { $0["name"] as? String }
    }

    private static func storagePath(from fileURL: URL) throws -> String {
        let path = fileURL.path.removingPercentEncoding ?? fileURL.path
        guard path == "/dav" || path.hasPrefix("/dav/") else { throw NSError(domain: "OpenList", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法识别 WebDAV 路径"]) }
        return String(path.dropFirst(4))
    }
}

enum WebDAV {
    static func request(_ url: URL, method: String, username: String, password: String, body: Data? = nil, destination: URL? = nil) async throws -> (Data, HTTPURLResponse) {
        var r = URLRequest(url: url); r.httpMethod = method; r.httpBody = body
        r.setValue("Basic \(Data("\(username):\(password)".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        if let destination { r.setValue(destination.absoluteString, forHTTPHeaderField: "Destination") }
        // Every previewed target is a new name.  With `Overwrite: T`, OpenList
        // first copies a multi-GB remote video as a rollback backup, which
        // locks its SQLite metadata database and causes the rename to fail.
        // Refuse collisions instead; a normal rename then stays server-side.
        if method == "MOVE" { r.setValue("F", forHTTPHeaderField: "Overwrite") }
        let (data, response) = try await URLSession.shared.data(for: r)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) || http.statusCode == 207 else { throw NSError(domain: "WebDAV", code: (response as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "服务器拒绝了请求"]) }
        return (data, http)
    }
    static func list(url: URL, username: String, password: String) async throws -> [RemoteEntry] {
        let xml = "<?xml version=\"1.0\"?><propfind xmlns=\"DAV:\"><prop><resourcetype/><getlastmodified/><getcontentlength/></prop></propfind>"
        var r = URLRequest(url: url); r.httpMethod = "PROPFIND"; r.httpBody = Data(xml.utf8); r.setValue("1", forHTTPHeaderField: "Depth"); r.setValue("text/xml", forHTTPHeaderField: "Content-Type"); r.setValue("Basic \(Data("\(username):\(password)".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 600
        cfg.waitsForConnectivity = false
        let session = URLSession(configuration: cfg)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: r)
        } catch {
            throw NSError(domain: "WebDAV", code: -1, userInfo: [NSLocalizedDescriptionKey: "请求失败：\(error.localizedDescription) URL=\(url.absoluteString)"])
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 207 else { throw NSError(domain: "WebDAV", code: (response as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "无法读取目录 状态=\((response as? HTTPURLResponse)?.statusCode ?? -1) URL=\(url.absoluteString)"]) }
        return DAVParser(base: url).parse(data)
    }
    static func move(from: URL, toName: String, username: String, password: String) async throws { let dest = from.deletingLastPathComponent().appendingPathComponent(toName); _ = try await request(from, method: "MOVE", username: username, password: password, destination: dest) }
}

final class DAVParser: NSObject, XMLParserDelegate {
    let base: URL; var values: [(String, Bool, Date?, Int64)] = []; var href = ""; var directory = false; var inHref = false
    var inModified = false; var modifiedText = ""; var modified: Date?
    var inLength = false; var lengthText = ""; var length: Int64 = 0
    init(base: URL) { self.base = base }
    func parse(_ data: Data) -> [RemoteEntry] { let p = XMLParser(data: data); p.delegate = self; p.parse(); return values.compactMap { href, dir, mod, size in guard let u = URL(string: href, relativeTo: base)?.absoluteURL, u.standardizedFileURL != base.standardizedFileURL else { return nil }; let name = u.lastPathComponent.removingPercentEncoding ?? u.lastPathComponent; return name.isEmpty ? nil : RemoteEntry(name: name, isDirectory: dir, url: u, modified: mod, size: size) } }
    private func localName(_ name: String) -> String { name.split(separator: ":").last.map(String.init)?.lowercased() ?? name.lowercased() }
    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes: [String : String] = [:]) { let name = localName(e); if name == "href" { inHref = true }; if name == "collection" { directory = true }; if name == "getlastmodified" { inModified = true; modifiedText = "" }; if name == "getcontentlength" { inLength = true; lengthText = "" } }
    func parser(_ parser: XMLParser, foundCharacters s: String) { if inHref { href += s }; if inModified { modifiedText += s }; if inLength { lengthText += s } }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) { let name = localName(e); if name == "href" { inHref = false }; if name == "getlastmodified" { inModified = false; let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"; modified = f.date(from: modifiedText.trimmingCharacters(in: .whitespacesAndNewlines)) }; if name == "getcontentlength" { inLength = false; length = Int64(lengthText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }; if name == "response" { values.append((href, directory, modified, length)); href = ""; directory = false; modified = nil; length = 0 } }
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    let onReturn: () -> Void
    var body: some View {
        VStack(spacing: 10) {
            HStack { Text("Infuse 改名工具").font(.headline); Spacer(); Text("已自动使用 AListHelper 的 WebDAV 账号").foregroundStyle(.secondary); Button("返回 AListHelper", action: onReturn) }.padding(.horizontal)
            HStack(spacing: 10) {
                Text("Bark 推送").font(.caption)
                TextField("输入 Bark Key，回车添加", text: $model.barkInput)
                    .textFieldStyle(.roundedBorder).frame(width: 240)
                    .onSubmit { model.addBarkKey() }
                Button("添加") { model.addBarkKey() }
                Button("测试") { TimedScheduler.bark("AListHelper 测试", "推送配置成功") }
                Spacer()
                TextField("服务器（默认 api.day.app）", text: Binding(
                    get: { UserDefaults.standard.string(forKey: "barkServer") ?? "" },
                    set: { UserDefaults.standard.set($0, forKey: "barkServer") }))
                    .textFieldStyle(.roundedBorder).frame(width: 170)
            }.padding(.horizontal)
            if !model.barkKeys.isEmpty {
                HStack(spacing: 8) {
                    ForEach(model.barkKeys) { k in
                        HStack(spacing: 6) {
                            Text(k.key.count > 10 ? String(k.key.prefix(10)) + "…" : k.key)
                                .font(.system(.caption, design: .monospaced))
                            Button { model.removeBarkKey(k.id) } label: {
                                Image(systemName: "minus.circle.fill")
                            }.buttonStyle(.borderless)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                }.padding(.horizontal)
            }
            // 改名根目录列表：右键加过的文件夹都在这里，可以逐个删掉（旧版只加不删，会残留已删除的目录）
            HStack(spacing: 8) {
                Text("改名根目录").font(.caption).foregroundStyle(.secondary)
                if model.renameRoots.isEmpty {
                    Text("还没有（右键文件夹 → 设定时改名）").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(model.renameRoots, id: \.self) { r in
                        HStack(spacing: 4) {
                            Text(r).font(.caption)
                            Button {
                                model.removeRoot(r)
                            } label: {
                                Image(systemName: "xmark.circle.fill").font(.caption2)
                            }
                            .buttonStyle(.borderless)
                            .help("从定时改名里移除这个根目录")
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                }
                Spacer()
            }.padding(.horizontal)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Toggle("定时改名", isOn: $model.scheduleEnabled)
                    Text("根目录").font(.caption)
                    TextField("例如 /kauke/剧集", text: Binding(
                        get: { model.timedRoot },
                        set: { model.saveTimedRoot($0) }))
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 260)
                    Button("立即执行") {
                        TimedScheduler.shared.runNowWithTimedLogic()
                        model.scheduleStatus = "已按定时改名逻辑开始执行（结果见日志/推送）"
                    }
                    .help("不等时间点，用定时改名同一套逻辑马上跑一次")
                    Button("添加时间") { model.addSchedule() }
                        .help("添加一个定时点（默认加到下一个空闲整点，添加后可在下方胶囊里直接改时间）")

                    Toggle("跳过压缩包", isOn: $model.skipArchives)
                        .help("勾选：定时改名完全不碰 zip（不下载/不解压/不上传）。取消勾选：先改完 mp4/mkv，最后再解压 zip")
                    Spacer()
                    if !model.scheduleStatus.isEmpty {
                        Text(model.scheduleStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !model.timedSchedules.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(model.timedSchedules) { sch in
                            HStack(spacing: 6) {
                                DatePicker("", selection: Binding(
                                    get: {
                                        Calendar.current.date(from: DateComponents(hour: sch.hour, minute: sch.minute)) ?? Date()
                                    },
                                    set: { model.updateSchedule(sch.id, date: $0) }),
                                    displayedComponents: .hourAndMinute)
                                    .labelsHidden()
                                    .frame(width: 78)
                                Button { model.removeSchedule(sch.id) } label: {
                                    Image(systemName: "minus.circle.fill")
                                }.buttonStyle(.borderless)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                        }
                    }
                }
            }.padding(.horizontal)
            HStack {
                Button("← 上一级", action: model.goUp).disabled(!model.canGoUp || model.isLoading)
                Button("下一步 →", action: model.goForward).disabled(!model.canGoForward || model.isLoading)
                Text("文件夹（双击进入）").font(.headline)
                Spacer()
                Text(model.status).foregroundStyle(.secondary).lineLimit(1)
            }.padding(.horizontal)
            HStack(spacing: 14) {
                VStack(alignment: .leading) { HStack { Text("剧名根目录：\(model.showName.isEmpty ? "未设置" : model.showName)"); Spacer(); Button("将当前文件夹设为剧名", action: model.setCurrentAsShow) }; List { ForEach(model.sortedEntries) { e in HStack { Image(systemName: e.isDirectory ? "folder" : "film"); Text(e.name) }.contentShape(Rectangle()).onTapGesture(count: 2) { model.open(e) }
    .contextMenu {
        if e.isDirectory {
            // 一个文件夹只能有一种改名规则，所以「模式」和「时间」必须一次选完：
            // 先把模式定下来，再在它下面挑时间（含新建时间点）。
            let path = model.davPath(of: e)
            Menu("设定时改名") {
                // 先选时间点，再选这个文件夹用哪种模式：
                // 同一个时间点可以给不同文件夹设不同模式（剧集 / 电影）。
                ForEach(model.timedSchedules) { sch in
                    Menu(String(format: "%02d:%02d  %@", sch.hour, sch.minute, sch.modeSummary)) {
                        ForEach(TimedRename.RenameMode.allCases) { mode in
                            Button(mode.title) { model.assignFolder(path, to: [sch.id], mode: mode) }
                        }
                    }
                }
                if model.timedSchedules.isEmpty {
                    Text("还没有时间点，下面可新建")
                }
                Divider()
                Menu(model.timedSchedules.isEmpty ? "全部时间（暂无时间点）"
                     : "全部时间（\(model.timedSchedules.count) 个）") {
                    ForEach(TimedRename.RenameMode.allCases) { mode in
                        Button(mode.title) {
                            model.assignFolder(path, to: model.timedSchedules.map(\.id), mode: mode)
                        }
                    }
                }
                .disabled(model.timedSchedules.isEmpty)
                Divider()
                Menu("新建时间点（自动找空闲整点）") {
                    ForEach(TimedRename.RenameMode.allCases) { mode in
                        Button(mode.title) { model.addSchedule(folders: [path], mode: mode) }
                    }
                }
            }
        }
    }
} }.id(model.sortMode) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                VStack(alignment: .leading) {
                    HStack(spacing: 10) {
                        TextField("自动从剧名文件夹填写，可修改", text: $model.showName)
                            .onChange(of: model.showName) { _, _ in model.refreshNames() }
                        TextField("手动季数（留空自动识别）", text: $model.manualSeason)
                            .frame(minWidth: 210, idealWidth: 230, maxWidth: 250)
                            .onChange(of: model.manualSeason) { _, _ in model.refreshNames() }
                    }
                    HStack(spacing: 8) {
                        Text("排序").font(.caption).foregroundStyle(.secondary)
                        Picker("", selection: $model.sortMode) {
                            Text("名字 A-Z").tag(0)
                            Text("修改时间（新→旧）").tag(1)
                            Text("剧集顺序").tag(2)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 380)
                        .onChange(of: model.sortMode) { _, _ in model.resortAndRename() }
                        Spacer()
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text("范围规则").font(.caption).foregroundStyle(.secondary)
                            Button {
                                model.seasonRules.append(SeasonRule())
                            } label: { Label("添加范围规则", systemImage: "plus.circle") }
                            .buttonStyle(.borderless)
                            Spacer()
                        }
                        ForEach($model.seasonRules) { $rule in
                            HStack(spacing: 5) {
                                Text("第").font(.caption)
                                TextField("1", text: $rule.start).frame(width: 44)
                                Text("集").font(.caption)
                                Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary)
                                TextField("12", text: $rule.end).frame(width: 44)
                                Text("集").font(.caption)
                                Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary)
                                TextField("1", text: $rule.season).frame(width: 44)
                                Text("季").font(.caption)
                                Button {
                                    model.seasonRules.removeAll { $0.id == rule.id }
                                    model.refreshNames()
                                } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                            }
                            .textFieldStyle(.roundedBorder)
                        }
                    }
                    .onChange(of: model.seasonRules) { _, _ in model.refreshNames() }

                    HStack {
                        Text(model.seasonLabel).foregroundStyle(.secondary)
                        Spacer()
                        Text(model.renameProgressText).font(.subheadline)
                        Text("\(Int(model.renameProgress * 100))%")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(model.completedVideoCount == model.totalVideoCount && model.totalVideoCount > 0 ? .green : .secondary)
                    }.frame(minHeight: 22)
                    ProgressView(value: model.renameProgress, total: 1)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: .infinity, minHeight: 6)
                    HStack { Button("全选") { for i in model.rows.indices { model.rows[i].selected = true } }; Button("全不选") { for i in model.rows.indices { model.rows[i].selected = false } }; Spacer(); Button("直接改名已选视频", action: model.renameSelected).disabled(!model.canRename) }
                    List {
                        ForEach($model.rows) { $row in
                            HStack {
                                Toggle("", isOn: $row.selected).labelsHidden()
                                VStack(alignment: .leading) {
                                    Text(row.entry.name)
                                    Text(row.proposed).foregroundStyle(.secondary)
                                    if !row.state.isEmpty {
                                        Text(row.state).font(.caption).foregroundStyle(row.state == "已完成" ? .green : .red)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }.padding(.horizontal)
        }.padding(.vertical, 8)
    }
}
