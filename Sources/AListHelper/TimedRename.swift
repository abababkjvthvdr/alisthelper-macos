import Foundation
import AppKit

/// 定时改名：固定根目录 Anime，下面每个子文件夹就是一个剧集（剧名=文件夹名）。
struct TimedRename {
    /// 目录下每个子文件夹都是一部剧：逐个处理（剧名=子文件夹名）
    @MainActor
    static func runSeriesContainer(url: URL, username: String, password: String, skip: String) async -> String? {
        guard let children = try? await WebDAV.list(url: url, username: username, password: password),
              !children.isEmpty else { return nil }
        let dirs = children.filter { $0.isDirectory }
        guard !dirs.isEmpty else { return nil }
        var parts: [String] = []
        for d in dirs {
            let r = await runFolder(path: d.url.path, davBase: url, username: username, password: password, showOverride: cleanShow(d.name))
            if !r.contains("没有视频更新") { parts.append(r) }
        }
        if parts.isEmpty { return nil }
        return parts.joined(separator: "\n")
    }

    /// 把路径解析成可访问的 WebDAV 地址
    static func resolveRootURL(_ raw: String, davBase: URL) -> URL? {
        var q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.hasPrefix("/dav") { q.removeFirst(4) }
        while q.count > 1 && q.hasSuffix("/") { q.removeLast() }
        guard q.hasPrefix("/") else { return nil }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "%"))
        let encoded = q.split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
        return URL(string: davBase.absoluteString + encoded + "/")
    }

    /// 把 WebDAV 服务器返回的 absoluteString 重新按百分号编码：
    /// URL 对象会把 `(2026)` 这种原样输出、却把中文编码，MOVE 的 Destination
    /// 因此对不上服务器上的真实文件名（404）。统一整条重新编码一遍。
    static func davEncoded(_ url: URL) -> String {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "%"))
        let parts = url.pathComponents.filter { $0 != "/" }
        let encoded = parts.map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }
            .joined(separator: "/")
        var s = url.scheme.map { "\($0)://" } ?? ""
        if let h = url.host { s += h }
        if let pt = url.port { s += ":\(pt)" }
        return s + "/" + encoded
    }

    nonisolated(unsafe) static var lastArchiveMessage = ""
    nonisolated(unsafe) static var lastSkipped = 0
    nonisolated(unsafe) static var lastDetails: [String] = []
    /// 字幕改名明细（原名 → 新名），推送里也要逐条写出来
    nonisolated(unsafe) static var lastSubtitleDetails: [String] = []
    /// 壳目录文件「上移/改名」明细（原名 → 新名）
    nonisolated(unsafe) static var lastFlattenDetails: [String] = []
    /// 已符合格式被跳过的文件名（要如实告诉用户，不能只说"没有更新"）
    nonisolated(unsafe) static var lastSkippedNames: [String] = []
    nonisolated(unsafe) static var lastRenamedThisCall = 0
    nonisolated(unsafe) static var lastRemovedThisCall = 0
    nonisolated(unsafe) static var totalSkipped = 0
    nonisolated(unsafe) static var totalRenamed = 0
    nonisolated(unsafe) static var totalRemoved = 0

    static func logError(_ msg: String) {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/AListHelperTimed.log")
        let line = "\(Date()) [诊断] \(msg)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: url) }
    }
    /// 定时改名按哪种规则跑。
    enum RenameMode: String, Codable, CaseIterable, Identifiable {
        case tv = "tv"
        case movie = "movie"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .tv: return "剧集模式"
            case .movie: return "电影模式"
            }
        }
        var detail: String {
            switch self {
            case .tv: return "子文件夹当剧名，视频改成「剧名 s01e01」，同集留最大"
            case .movie: return "子文件夹当片名，视频改成「片名」，按年份+部号去重留最大"
            }
        }
    }

    struct Schedule: Codable, Identifiable, Equatable {
        var id = UUID()
        var hour: Int
        var minute: Int
        var folders: [String] = []      // 右键选中的根目录（dav 路径），下一层才是剧名
        /// true = 右键指定过文件夹；false/缺省 = 默认定时点
        var isFolderBound: Bool? = nil
        /// 改名模式（老字段）：没有按文件夹单独指定时用它兜底。
        /// tv = 剧集规则（剧名 s01e01），movie = 电影规则（片名）
        var mode: String = RenameMode.tv.rawValue
        /// 每个文件夹各自的改名模式：路径 → tv / movie。
        /// 用户的要求：「同一个时间点，一个文件夹走剧集模式，另一个文件夹走电影模式」——
        /// 以前模式挂在时间点上，只能二选一；现在按文件夹记。
        var folderModes: [String: String]? = nil

        var renameMode: RenameMode { RenameMode(rawValue: mode) ?? .tv }

        /// 这个文件夹在这个时间点用什么模式。
        /// 优先用「按文件夹单独设过的」；没设过就按目录名猜（剧集/动漫/TV → 剧集，电影/Movies → 电影），
        /// 这样就算时间点上残留了「电影模式」，也不会误扫剧集目录把整季当重复删掉。
        func mode(for path: String) -> RenameMode {
            if let raw = folderModes?[path], let m = RenameMode(rawValue: raw) { return m }
            let lower = path.lowercased()
            if lower.contains("电影") || lower.contains("movie") { return .movie }
            if lower.contains("剧集") || lower.contains("动漫") || lower.contains("tv")
                || lower.contains("series") || lower.contains("电视剧") { return .tv }
            return renameMode
        }

        /// 这个时间点一共涉及几种模式（界面上显示用）
        var modeSummary: String {
            let modes = Set(folders.map { mode(for: $0).rawValue })
            if folders.isEmpty || modes.count > 1 {
                return modes.count > 1 ? "剧集+电影" : renameMode.title
            }
            return mode(for: folders[0]).title
        }

        /// 是否真的属于"右键指定文件夹"的定时点
        var usesExplicitFolders: Bool {
            if isFolderBound == true { return !folders.isEmpty }
            // 兼容旧数据：旧版新增时间时会自动塞入根目录，
            // 若 folders 全是根目录本身，视为默认（非指定）
            guard !folders.isEmpty else { return false }
            let root = TimedRename.loadRoots().first ?? ""
            let norm = { (s: String) -> String in
                var v = s
                if v.hasPrefix("/dav") { v.removeFirst(4) }
                while v.count > 1 && v.hasSuffix("/") { v.removeLast() }
                return v
            }
            let r = norm(root)
            let kauke = norm(root.hasPrefix("/kauke") ? root : "/kauke" + root)
            return folders.contains { norm($0) != r && norm($0) != kauke }
        }
    }

    static let rootKey = "timedRootPath"          // 例如 /Mediary Scout/Anime（dav 之后的部分）
    /// 默认定时改名要扫的根目录（Anime 动漫 / TV 电视剧 / Movies 电影）
    /// Mediary Scout 那套根目录已废弃（用户删了那个文件夹），不再默认扫。
    /// 现在根目录完全由用户自己选，可多选；下一层文件夹当剧名/片名。
    static let defaultRoots: [String] = []

    static let rootsKey = "timedRenameRoots"

    static func loadRoots() -> [String] {
        // 只认 timedRenameRoots（用户右键选过/界面上保留的）。
        // 以前这里会回退到旧键 timedRootPath —— 那个值是废弃的 /Mediary Scout/Anime，
        // 用户删掉列表里的项后，旧键又把目录带回来，定时一跑就去扫，看起来像「文件夹又长出来了」。
        let list = (UserDefaults.standard.stringArray(forKey: rootsKey) ?? [])
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.contains("Mediary Scout") }
        return list
    }

    static func saveRoots(_ list: [String]) {
        let clean = list.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        UserDefaults.standard.set(clean, forKey: rootsKey)
        // 同步清掉旧键，避免任何代码路径再读到废弃目录
        UserDefaults.standard.removeObject(forKey: rootKey)
        if clean.isEmpty { UserDefaults.standard.removeObject(forKey: rootKey) }
    }
    /// 电影类的根目录：不分季，直接用文件夹名当片名
    static func isMoviesRoot(_ p: String) -> Bool {
        p.lowercased().contains("/movies")
    }
    /// 定时改名时完全跳过 zip（不下载/不解压/不上传）
    static let skipArchiveKey = "timedSkipArchives"
    /// 运行时使用：本次是否跳过压缩包（由界面设置写入）
    nonisolated(unsafe) static var skipArchivesRuntime = true
    static let listKey = "timedSchedules"

    static func loadSchedules() -> [Schedule] {
        guard let d = UserDefaults.standard.data(forKey: listKey),
              let v = try? JSONDecoder().decode([Schedule].self, from: d) else { return [] }
        return v.sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
    }

    static func save(_ list: [Schedule]) {
        if let d = try? JSONEncoder().encode(list) { UserDefaults.standard.set(d, forKey: listKey) }
    }

    /// 对单个文件夹执行改名：剧名 = 文件夹名
    /// 记录每个文件夹最近一次改名的日期，同一天不重复处理
    struct BarkKey: Codable, Identifiable, Equatable { var id = UUID(); var key: String }
    static let barkListKey = "barkKeyList"

    static func loadBarkKeys() -> [BarkKey] {
        guard let d = UserDefaults.standard.data(forKey: barkListKey),
              let v = try? JSONDecoder().decode([BarkKey].self, from: d) else { return [] }
        return v
    }
    static func saveBarkKeys(_ list: [BarkKey]) {
        if let d = try? JSONEncoder().encode(list) { UserDefaults.standard.set(d, forKey: barkListKey) }
    }

    static let doneKey = "timedDoneMap"

    static func doneMap() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: doneKey) as? [String: String] ?? [:]
    }

    static func markDone(_ path: String) {
        var m = doneMap()
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        m[path] = f.string(from: Date())
        UserDefaults.standard.set(m, forKey: doneKey)
    }

    static func isDoneToday(_ path: String) -> Bool {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return doneMap()[path] == f.string(from: Date())
    }

    /// 电影用：只去掉 {tmdb-xxx} 标记，【保留年份】
    /// 生化危机：爆发夜 (2026) {tmdb-1423191} → 生化危机：爆发夜 (2026)
    /// 续集按写法A，数字留在片名里：复仇者联盟 2 (2015) {tmdb-xxx} → 复仇者联盟 2 (2015)
    static func cleanMovieName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = s.range(of: #"\s*\{tmdb-?\d+\}\s*$"#, options: .regularExpression) { s.removeSubrange(r) }
        if let r = s.range(of: #"\s*\{[^}]*\}\s*$"#, options: .regularExpression) { s.removeSubrange(r) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 去掉文件夹名尾部的年份和 tmdb 标记：仙逆 (2023) {tmdb-223911} → 仙逆
    static func cleanShow(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"\s*\{tmdb-?\d+\}\s*$"#,
            #"\s*[\[【(（]\s*(19|20)\d{2}\s*[\]】)）]\s*$"#,
            #"\s*\{.*\}\s*$"#
        ]
        for p in patterns {
            if let r = s.range(of: p, options: .regularExpression) { s.removeSubrange(r) }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - TMDB 目录名

    /// 与 Mediary Scout 一致的目录写法：`完美世界 (2021) {tmdb-124003}`、`七宗罪 (1995) {tmdb-40096}`
    static func tmdbFolderName(_ item: TmdbItem) -> String {
        let base = item.folderName
        return item.id.isEmpty ? base : "\(base) {tmdb-\(item.id)}"
    }

    /// 目录名里已经带了 tmdb 标记？
    static func tmdbID(inFolderName name: String) -> String? {
        guard let r = name.range(of: #"\{tmdb-?\d+\}"#, options: .regularExpression) else { return nil }
        return String(name[r]).filter(\.isNumber)
    }

    /// 按 TMDB 正式写法重排整部剧/整部电影：
    /// - 目录名 → `剧名 (年份) {tmdb-id}` / `片名 (年份) {tmdb-id}`
    /// - 视频 → `剧名 s01e01.ext` / `片名.ext`
    ///
    /// TMDB 搜不到（断网、冷门片）就保持原来的目录名，只改名视频。
    @MainActor
    static func organize(folder: ResourceCenter.MediaFolder, currentName: String,
                         username: String, password: String) async -> String {
        // 同一个原则：剧集放剧集里，电影放电影里。整理时按 TMDB 再确认一次，
        // 放错分类的（电影在 剧集/ 下、或反过来）顺手挪到正确的分类目录。
        // 分类以调用方给的为准（剧集目录里的就是剧集）。
        // 以前这里会拿 TMDB 的 kind 反过来改分类：TMDB 一判成 movie，
        // 整部剧就按「片名」规则改名，还会把「重复」文件删掉 ——
        // 用户看到的「已经改好名的剧集突然被按电影规则改了、文件还少了」就是这个。
        let isMovie = (folder == .movie)
        let port = UserDefaults(suiteName: "com.local.AListHelper")?.integer(forKey: "port") ?? 0
        guard let base = URL(string: "http://127.0.0.1:\(port == 0 ? 5245 : port)/dav/") else { return "" }
        skipArchivesRuntime =
            UserDefaults.standard.object(forKey: TimedRename.skipArchiveKey) as? Bool ?? true

        // 0. 先把「电影/剧集」记进追更缓存：以后搜不到也按这个走
        ResourceCenter.shared.learnMediaKind(title: currentName, isMovie: isMovie)

        // 1. 先定目录名：TMDB 正式写法
        //    `鬼谜东宫 (2026) {tmdb-279323}`——带 tmdb id，跟 Mediary Scout / Infuse 的
        //    `完美世界 (2021) {tmdb-124003}` 一模一样，Infuse 不会把同名剧/电影搞混。
        //    找不到 TMDB 就沿用原名（去乱码），绝不乱编号。
        // 用户的规则（第 N 次强调）：「文件夹写什么里面就改什么」。
        // 目录已经在盘上、名字就是他定的（`梦女孩 Dreamgirls (2006)`），
        // 就以这个目录名为准，**不再去 TMDB 改它、也不拿 TMDB 名去推文件名**。
        // 以前这一步会重新查 TMDB 并替换成 `tmdbFolderName(...)`，
        // 名字一变，后面就按「新名字」找目录，找不到 → 文件一个都没改（梦女孩就是这样）。
        var finalName = currentName
        let existingURL = resolveRootURL("/kauke/" + folder.rawValue + "/" + currentName, davBase: base)
        let alreadyExists = existingURL.map { _ in false } ?? false
        var dirOnDisk = false
        if let u = existingURL {
            dirOnDisk = await folderExists(u, username: username, password: password)
        }
        if dirOnDisk {
            finalName = currentName
            logError("【整理】目录已存在，按文件夹名整理：\(currentName)")
        }
        // TMDB 只用来取海报，**不参与命名**（用户：「tmdb只用海报 名字不用」）。
        // 以前这里会把目录改成 `剧名 (年份) {tmdb-id}`，用户自己定的名字被覆盖，
        // 文件名也跟着变 —— 现在目录名只认用户/盘上已有的名字。
        _ = alreadyExists
        let path = "/kauke/" + folder.rawValue + "/" + finalName
        _ = path
        logError("【整理】类别=\(folder.rawValue) 原名=\(currentName) 新名=\(finalName) path=\(path)")
        guard let dirURL = resolveRootURL(path, davBase: base) else {
            logError("【整理】路径无效：\(path)")
            return "\(currentName)：路径无效"
        }

        // 2. 目录不存在就按老名字找（追更项里存过的好几个名字都试一遍），
        //    找到再挪成正式名字
        var workDir = dirURL
        if !(await folderExists(dirURL, username: username, password: password)) {
            var candidates: [String] = [currentName]
            ResourceCenter.shared.alternateNames(for: currentName).forEach { n in
                if !candidates.contains(n) { candidates.append(n) }
            }
            var found: URL?
            for c in candidates {
                guard let u = resolveRootURL("/kauke/" + folder.rawValue + "/" + c, davBase: base) else { continue }
                if await folderExists(u, username: username, password: password) { found = u; break }
            }
            var resolved = found
            if resolved == nil {
                // 把「试过哪些名字」写清楚，否则用户只看到「目录不存在」，没法判断是名字问题还是路径问题
                logError("【整理】目录不存在：\(path)（试过：\(candidates.joined(separator: " / "))）")
                // 兜底：在分类目录里按「名字包含剧名」找一次
                //（`完美世界` 和 `完美世界 (2021) {tmdb-124003}` 必须是同一个文件夹）
                if let hit = await findShowFolder("kauke/" + folder.rawValue, showName: finalName,
                                                  username: username, password: password, davBase: base) {
                    logError("【整理】兜底找到同名剧的文件夹：\(hit.name)")
                    if await moveItem(hit.url, toName: finalName, in: hit.url.deletingLastPathComponent(),
                                      username: username, password: password) {
                        resolved = URL(fileURLWithPath: hit.url.path)
                            .deletingLastPathComponent().appendingPathComponent(finalName, isDirectory: true)
                    } else {
                        resolved = hit.url   // 挪不动就用它，至少视频改名照做
                    }
                }
            }
            // 最后一层兜底：**用原名的目录**照样干活。
            // 以前这里直接 return「目录不存在」，电影存完就一个字都不改 ——
            // 用户看到的正是「电影你没改名」：`匹诺曹：弦断 (2026)/` 里躺着
            // `Pinocchio.Unstrung.2026.1080p.BluRay…mp4`。目录明明在，只是名字对不上 TMDB 的新写法。
            if resolved == nil, folder == .movie {
                if let raw = resolveRootURL("/kauke/电影/" + currentName, davBase: base),
                   await folderExists(raw, username: username, password: password) {
                    logError("【整理】按片名兜底找到：\(raw.path)")
                    resolved = raw
                } else if let hit = await findShowFolder("kauke/电影", showName: cleanMovieName(currentName),
                                                         username: username, password: password, davBase: base) {
                    logError("【整理】电影兜底：\(hit.name)")
                    resolved = hit.url
                }
            }
            guard let oldURL = resolved else {
                logError("【整理】找不到任何同名剧文件夹：\(path)")
                return "\(currentName)：目录不存在"
            }
            if oldURL.lastPathComponent.removingPercentEncoding != finalName {
                if !(await moveItem(oldURL, toName: finalName, in: oldURL.deletingLastPathComponent(),
                                    username: username, password: password)) {
                    // 挪不动就用老目录，至少视频改名照做
                    workDir = oldURL
                }
            } else {
                workDir = oldURL
            }
        }

        // 3. 视频改名：**文件名 = 文件夹名，原样照抄（保留年份）**。
        //
        // 用户的规则（最后定稿）：
        //   文件夹 `梦女孩 Dreamgirls (2006)`
        //   → 里面文件必须是 `梦女孩 Dreamgirls (2006).mkv`
        //
        // 以前这里走 cleanShow 会把 `(2006)` 裁掉，得到 `梦女孩 Dreamgirls.mkv` ——
        // 和用户要的不一样。现在只去掉 `{tmdb-…}`、`{tvdb-…}` 这种元数据标记，
        // 括号里的年份**一律保留**。
        // 文件夹名**原样**作为文件名基准：不裁年份、不去括号、不认「第几部」。
        // 用户：「(2026) 不是年份的事，是我写的名字而已，我文件夹写什么就里面改什么」。
        let pretty = finalName.trimmingCharacters(in: .whitespacesAndNewlines)
        logError("【整理】视频按文件夹名改名 → \(pretty)")
        if isMovie {
            return await runMovieFolder(dirURL: workDir, name: pretty, show: pretty,
                                        username: username, password: password,
                                        folderTitle: pretty)
        }
        return await runFolder(path: workDir.path, davBase: base, username: username, password: password,
                               showOverride: pretty, forceSelfSeries: true)
    }

    /// 在分类目录（`kauke/剧集`、`kauke/电影`）里找「这部剧」已有的文件夹。
    ///
    /// 用户的原话：「同一个剧只能有一个文件夹，我搜了两遍完美世界你给我保存成两个」。
    /// 以前只按 `剧名 (年份)` 精确找，而 TMDB 不在线时存的是 `完美世界`、
    /// 在线时存的是 `完美世界 (2021) {tmdb-124003}`，于是同一个关键词会开出两个目录。
    /// 这里按「去括号、去 tmdb 标记、去画质词后的纯剧名互相包含」来认，只返回一个。
    static func findShowFolder(_ dirPath: String, showName: String,
                               username: String, password: String, davBase: URL) async -> RemoteEntry? {
        guard let root = resolveRootURL("/" + dirPath, davBase: davBase),
              let entries = try? await WebDAV.list(url: root, username: username, password: password) else {
            return nil
        }
        let want = showKey(showName)
        guard want.count >= 2 else { return nil }
        let dirs = entries.filter(\.isDirectory)
        // 1) 纯剧名完全一致
        if let exact = dirs.first(where: { showKey($0.name) == want }) { return exact }
        // 2) 含剧名（`完美世界 4K 更新至289集`），取名字最短的（最像正规的那个）
        let loose = dirs.filter { showKey($0.name).contains(want) || want.contains(showKey($0.name)) }
        return loose.min { $0.name.count < $1.name.count }
    }

    /// 比对用的「纯剧名」：去掉年份、tmdb 标记、季/部、画质词，只留中文和字母数字
    static func showKey(_ name: String) -> String {
        var s = cleanShow(name)
        s = s.replacingOccurrences(of: #"\s*(第.{1,3}[季部]|Season\s*\d+)"#, with: "", options: .regularExpression)
        for noise in ["4K", "8K", "1080P", "2160P", "高码率", "高画质", "蓝光", "更新至", "完结", "全"] {
            s = s.replacingOccurrences(of: noise, with: "", options: [.caseInsensitive])
        }
        return String(s.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    static func folderExists(_ url: URL, username: String, password: String) async -> Bool {
        (try? await WebDAV.list(url: url, username: username, password: password)) != nil
    }

    /// WebDAV MOVE：把 src 挪到 parent 下、并改名为 name。
    static func moveItem(_ src: URL, toName name: String, in parent: URL,
                         username: String, password: String) async -> Bool {
        // WebDAV MOVE 对几 GB 的远程文件会挂到超时；走 OpenList 的 move 接口，秒级完成。
        guard let token = try? await OpenListAPI.login(for: src, username: username, password: password) else {
            return false
        }
        // 同目录改名优先用 rename 接口：move 在「原地改名」时会把源文件名误判成已存在
        // 并返回 `file [xxx] exists`（实测），导致电影文件永远改不了名。
        let sameDir = src.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL
        if sameDir, (try? await OpenListAPI.rename(src, toName: name, token: token)) != nil { return true }
        if (try? await OpenListAPI.move(src, to: parent, newName: name, token: token)) != nil { return true }
        // 目标已存在时换个名字再来一次，绝不覆盖用户已有的文件
        let alt = uniqueName(base: name, taken: Set(await OpenListAPI.listNames(parent, token: token)))
        return (try? await OpenListAPI.move(src, to: parent, newName: alt, token: token)) != nil
    }

    /// 只会做「同一分类（剧集/电影）内」的目录操作：建目录、移动、创建即回滚。
    /// **绝不**往「剧集/某部剧」里面合并别的剧，也绝不改分类目录名。
    private static func logApiMove(_ from: String, _ to: String) {
        logError("【目录】移动 \(from) → \(to)（仅限同一分类内，可预览可回滚）")
    }

    /// 建目录（WebDAV MKCOL）。已存在返回 true。
    static func makeCollection(_ url: URL, username: String, password: String) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = "MKCOL"
        let auth = "Basic \(Data("\(username):\(password)".utf8).base64EncodedString())"
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        if let (_, resp) = try? await URLSession.shared.data(for: req),
           let code = (resp as? HTTPURLResponse)?.statusCode, code < 300 { return true }
        return await folderExists(url, username: username, password: password)
    }

    /// `片名.mkv` 重名了 → `片名 (2).mkv`
    static func uniqueName(base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        let ns = base as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        for i in 2...99 {
            let candidate = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            if !taken.contains(candidate) { return candidate }
        }
        return base
    }

    @MainActor
    /// 处理一个目录：
    /// - 如果下面直接有视频，或下面的子目录里直接有视频 → 自己就是剧集文件夹
    /// - 否则 → 自己只是容器，对每个子目录递归处理
    static func runFolder(path: String, davBase: URL, username: String, password: String, showOverride: String? = nil, forceSelfSeries: Bool = false) async -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("/dav") { p.removeFirst(4) }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        guard !p.isEmpty, let url = resolveRootURL(p, davBase: davBase) else { return "路径无效" }

        let entries = (try? await WebDAV.list(url: url, username: username, password: password)) ?? []
        let directVideos = entries.filter { !$0.isDirectory && AppModel.isVideo($0.name) }
        let subDirs = entries.filter { $0.isDirectory }

        // 右键单独指定的文件夹：这个文件夹自己就是剧集，不再往下猜
        // 但季仍然按子目录名区分（Season 01 / 第2部 …）
        if forceSelfSeries {
            let show = showOverride ?? cleanShow((p as NSString).lastPathComponent)
            logError("【扫描-指定】\(p) 作为剧集《\(show)》，子目录:\(subDirs.map { $0.name })")
            return await processSeries(url: url, show: show, davBase: davBase, username: username, password: password)
        }

        // 自己就是剧集文件夹？
        var selfIsSeries = !directVideos.isEmpty
        if !selfIsSeries {
            for d in subDirs {
                if let inner = try? await WebDAV.list(url: d.url, username: username, password: password),
                   inner.contains(where: { !$0.isDirectory && AppModel.isVideo($0.name) || $0.name.lowercased().hasSuffix(".zip") }) {
                    selfIsSeries = true; break
                }
            }
        }
        // 子目录既是季（Season 01）又是剧集文件夹的情况：Season 也算"下面是视频"
        if !selfIsSeries {
            for d in subDirs where AppModel.seasonNumberInName(d.name) != nil {
                if let inner = try? await WebDAV.list(url: d.url, username: username, password: password),
                   inner.contains(where: { !$0.isDirectory && AppModel.isVideo($0.name) }) {
                    selfIsSeries = true; break
                }
            }
        }

        let show = showOverride ?? cleanShow((p as NSString).lastPathComponent)
        logError("【扫描】\(p) 自己=剧集:\(selfIsSeries) 子目录:\(subDirs.map { $0.name })")

        if selfIsSeries {
            return await processSeries(url: url, show: show, davBase: davBase, username: username, password: password)
        }
        // 容器（默认定时点）：下一层每个子文件夹就是一部剧，剧名 = 文件夹名，
        // 直接处理该文件夹（内含的 Season 子目录仍按季区分）
        var done: [String] = []      // 有改名的
        var skipped: [String] = []   // 全部符合格式、跳过的文件夹
        for d in subDirs {
            let r = await runFolder(path: d.url.path, davBase: davBase, username: username, password: password,
                                    showOverride: cleanShow(d.name), forceSelfSeries: true)
            let short = cleanShow(d.name)
            if r.contains("已全部符合") || r.contains("没有新视频") || r.contains("没有视频更新") {
                skipped.append(short)
            } else {
                done.append(r)
            }
        }
        // 有改名的照常汇报；跳过的也如实说明是哪几个文件夹，不逐个列文件
        if done.isEmpty {
            if skipped.isEmpty { return "\(show)：没有找到需要处理的剧集" }
            return "\(show)：以下 \(skipped.count) 部剧已全部符合改名格式，已跳过\n  " + skipped.joined(separator: "、")
        }
        if !skipped.isEmpty {
            done.append("已全部符合改名格式跳过：\(skipped.joined(separator: "、"))")
        }
        return done.joined(separator: "\n")
    }

    /// 自动巡检转存的库根目录（dav 之后的部分）。
    ///
    /// 和 mediscout 完全同级：`dav/kauke/剧集/…`、`dav/kauke/电影/…`，
    /// 不再套一层 Mediary Scout、也不在剧集下面再放动漫（动漫=剧集，改名规则一样）。
    static var libraryRoots: [String] {
        ["/kauke/" + ResourceCenter.MediaFolder.tv.rawValue,
         "/kauke/" + ResourceCenter.MediaFolder.movie.rawValue]
    }

    /// 转存之后「紧接着改名」：只处理刚转存的那一部，不扫全盘。
    ///
    /// - 剧集：`剧集/剧名/` 直接当成这部剧的文件夹（Season 子目录照常按季处理）
    /// - 电影：`电影/片名/` 按电影规则，片名=文件夹名（保留年份）
    ///
    /// 返回一行人类可读结果，给巡检推送用。
    @MainActor
    static func polish(showFolder: String, isMovie: Bool,
                       username: String, password: String) async -> String {
        // 目录名统一成 Mediary Scout 那种 TMDB 写法：`鬼谜东宫 (2026) {tmdb-123}`
        // 顺手把视频改成 `剧名 s01e01.ext` / `片名.ext`
        await organize(folder: isMovie ? .movie : .tv, currentName: showFolder,
                       username: username, password: password)
    }

    /// 处理一个电影目录：目录名就是片名。
    ///
    /// 电影不像剧集分季，但**可以有多部**（`复仇者联盟 1/2/3/4`、
    /// `指环王 part1/part2`、「上下集」「CD1/CD2」），所以：
    /// - 有 1 个视频 → `片名.ext`
    /// - 有多个视频 → 按字幕/部号命名：`片名 2.ext`、`片名 part1.ext`、`片名 上.ext`
    /// - 认不出部号又不止一个 → 保留原名，不乱改名、更不删文件
    ///
    /// 子目录（夸克整包转存的壳、花絮目录）里的视频先收进片名目录，
    /// 收完空掉的壳目录删掉。
    @MainActor
    static func runMovieFolder(dirURL: URL, name: String, show: String,
                               username: String, password: String,
                               folderTitle: String? = nil) async -> String {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: cfg)

        func list(_ u: URL) async -> [RemoteEntry] {
            (try? await WebDAV.list(url: u, username: username, password: password)) ?? []
        }
        let token = (try? await OpenListAPI.login(for: dirURL, username: username, password: password))
        func delete(_ u: URL) async -> Bool {
            guard let token else { return false }
            return (try? await OpenListAPI.remove(u, token: token)) != nil
        }
        _ = session

        guard (try? await WebDAV.list(url: dirURL, username: username, password: password)) != nil else {
            return "\(show)：目录读取失败"
        }
        let top = await list(dirURL)

        // 1. 收视频：子目录（壳/花絮）里的也算
        var videos: [RemoteEntry] = top.filter { !$0.isDirectory && AppModel.isVideo($0.name) }
        var junkDirs: [URL] = []
        for sub in top.filter({ $0.isDirectory }) {
            let inner = await list(sub.url)
            let v1 = inner.filter { !$0.isDirectory && AppModel.isVideo($0.name) }
            if !v1.isEmpty { junkDirs.append(sub.url) }
            videos += v1
            for sub2 in inner.filter({ $0.isDirectory }) {
                let inner2 = await list(sub2.url)
                let v2 = inner2.filter { !$0.isDirectory && AppModel.isVideo($0.name) }
                if !v2.isEmpty { junkDirs.append(sub2.url) }
                videos += v2
            }
        }
        guard !videos.isEmpty else {
            for d in junkDirs { _ = await delete(d) }
            return "\(show)：没有视频更新，已存视频改名跳过"
        }

        // ===== 剧集目录绝不能用电影规则 =====
        // 电影规则会把「同一部片的不同备份」只留最大的一个、其余删掉；
        // 剧集是一集一个文件，照这个跑就等于把整季删了。
        // （用户的好搭档 (2024)：17 集被电影模式改成 1 个 `好搭档 (2024).mkv`，其余全删。）
        // 只要有两集以上带集号，或者有季/部子文件夹，就判定是剧集：直接跳过，一个文件都不动。
        let seasonSubdirs = top.filter { $0.isDirectory && ManualOrganize.folderSeason($0.name) != nil }
        let episodic = videos.filter { AppModel.episodeNumber($0.name) != nil }
        if !seasonSubdirs.isEmpty || episodic.count >= 2 {
            logError("【电影】\(show)：有 \(videos.count) 个视频（\(episodic.count) 个带集号）、\(seasonSubdirs.count) 个季文件夹，判定为剧集 → 跳过电影模式，不动任何文件")
            return "\(show)：这是剧集（\(videos.count) 集），不是电影；电影模式已跳过，一个文件都没动"
        }

        // 2. 每个视频的目标名：单文件 → 片名；多文件 → 片名 + 部号
        var renamed = 0
        var details: [String] = []
        // 传进去的片名就是**文件夹名原文**：写什么就改什么
        let targets = movieTargetNames(show: folderTitle ?? show, videos: videos)
        // 没进 targets 的就是同一部片的重复备份（不同画质/来源）：只留最大的，其余删掉
        var removedDup = 0
        for v in videos where targets?[v.url.absoluteString] == nil {
            if await delete(v.url) { removedDup += 1 }
        }
        var taken: Set<String> = []
        if let names = targets {
            for v in videos {
                guard let target = names[v.url.absoluteString] else { continue }
                if taken.contains(target) { continue }
                taken.insert(target)
                let inPlace = v.url.deletingLastPathComponent().standardizedFileURL == dirURL.standardizedFileURL
                if inPlace && v.name == target { continue }
                if await moveItem(v.url, toName: target, in: dirURL, username: username, password: password) {
                    renamed += 1
                    details.append("\(v.name) → \(target)")
                } else {
                    logError("\(show)：\(v.name) → \(target) 失败")
                }
            }
        } else {
        }

        // 3. 收完的视频如果把它所在的壳目录搬空了，就删掉空目录（不删任何视频）
        var removedDirs = 0
        for d in junkDirs {
            let left = await list(d)
            if left.filter({ !$0.isDirectory && AppModel.isVideo($0.name) }).isEmpty {
                for sub in left.filter({ $0.isDirectory }) { _ = await delete(sub.url) }
                if await delete(d) { removedDirs += 1 }
            }
        }
        _ = name
        lastRenamedThisCall = renamed
        lastSkipped = renamed == 0 ? 1 : 0
        lastRemovedThisCall = removedDup
        lastDetails = details
        if renamed == 0 && removedDirs == 0 {
            return "\(show)：没有视频更新，已存视频改名跳过"
        }
        var msg = "\(show)：改名 \(renamed) 个"
        if removedDirs > 0 { msg += "，清理空目录 \(removedDirs) 个" }
        if !details.isEmpty { msg += "\n" + details.map { "  " + $0 }.joined(separator: "\n") }
        return msg
    }

    /// 给电影目录里的每个视频算目标名。
    ///
    /// 规则（都保留扩展名）：
    /// - 只有 1 个视频 → `片名`
    /// - 有部号 → `片名 <部号>`：`Se7en.1995.CD2` → `七宗罪 2`、`xxx part1` → `七宗罪 part1`、
    ///   `复仇者联盟2` → `复仇者联盟 2`、`xxx.下` → `七宗罪 下`
    /// - 认不出部号又不止一个 → 返回 nil（保持原名，不乱动）
    static func movieTargetNames(show: String, videos: [RemoteEntry]) -> [String: String]? {
        guard !videos.isEmpty else { return nil }
        // ===== 先按「同一版本」分组，再在组内留最大的 =====
        //
        // 用户的原话：「同一版本留最大的，可是同一版本可能名字还不一样，
        //   他们应该有一个共同点就是这部电影的年份或者多少部一样，
        //   比如 2002 年或者什么 1，就是第一部」。
        //
        // 为什么必须分组：以前整部电影目录只留一个文件（`ranked.first`），
        // 于是《七宗罪》和《七宗罪2》会被当成「同一个片的重复画质」只留一个 —— 直接丢片。
        // 现在的判据是**版本指纹**：年份 + 部号。指纹相同的才算重复，不同的各留各的。
        // 只有一个视频：直接叫文件夹名，不做任何部号判断。
        // 用户：「梦女孩文件夹里面就应该是 梦女孩.mp4/mkv」——
        // 以前单个文件也可能因为名字里带 `(1)` 被 partTag 认成「第 1 部」而改错名。
        if videos.count == 1, let only = videos.first {
            let ext = (only.name as NSString).pathExtension
            return [only.url.absoluteString: ext.isEmpty ? show : "\(show).\(ext)"]
        }

        struct VersionKey: Hashable { var year: Int; var part: String }
        let groups = Dictionary(grouping: videos) { v -> VersionKey in
            VersionKey(year: movieYear(in: v.name) ?? 0, part: cleanPartTag(of: v.name))
        }

        var out: [String: String] = [:]
        var used: Set<String> = []
        let keys = groups.keys.sorted { a, b in
            if a.year != b.year { return a.year < b.year }
            return a.part.localizedStandardCompare(b.part) == .orderedAscending
        }
        for key in keys {
            guard let members = groups[key], !members.isEmpty else { continue }
            // 组内：体积优先；一样大就中文名优先，再按名字稳定排序
            let ranked = members.sorted { a, b in
                if a.size != b.size { return a.size > b.size }
                let ha = a.name.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                let hb = b.name.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                if ha != hb { return ha }
                return a.name < b.name
            }
            // 用户的要求：「以后电影里面的文件夹名字就是里面视频文件的名字」。
            // 所以文件名的基准**永远是文件夹名**，不看原文件名里写了什么 ——
            // 以前 `梦女孩.2002.mkv` 这种在整理时可能因为认不出部号被跳过，
            // 结果目录叫《梦女孩》、文件还叫别的名字。
            guard let keep = ranked.first else { continue }
            let ext = (keep.name as NSString).pathExtension
            // 有多部才带部号；单部就直接用片名
            let base = key.part.isEmpty ? show : "\(show) \(key.part)"
            var target = ext.isEmpty ? base : "\(base).\(ext)"
            if used.contains(target) {
                // 极端情况：同一年同部号被拆成两组 → 加序号，绝不互相覆盖
                var n = 2
                while used.contains("\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")) { n += 1 }
                target = "\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            }
            used.insert(target)
            out[keep.url.absoluteString] = target
        }
        return out.isEmpty ? nil : out
    }

    /// 只去掉 `{tmdb-123}` / `{tvdb-456}` / `{imdb-tt…}` 这类元数据标记，
    /// **保留 `(2006)` 这种年份**（用户的规则：文件夹名原样成为文件名）。
    static func stripMetaTags(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"\s*\{tmdb-?\d+\}\s*$"#,
            #"\s*\{tvdb-?\d+\}\s*$"#,
            #"\s*\{imdb-?[A-Za-z0-9]+\}\s*$"#,
            #"\s*\{[A-Za-z]+-?[A-Za-z0-9]*\}\s*$"#,
        ]
        for p in patterns {
            if let r = s.range(of: p, options: .regularExpression) { s.removeSubrange(r) }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// partTag 的「干净版」：先去掉 `(1)` `(2)` `(3)` 这类重复下载标记，再认部号。
    /// 否则 `...-CSWEB(1).mkv` 会被当成「第 1 部」，跟真正的 CD1/CD2 混淆。
    static func cleanPartTag(of fileName: String) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        let stripped = stem.replacingOccurrences(of: #"\s*\(\d{1,2}\)\s*$"#, with: "",
                                                 options: .regularExpression)
        // 只有一个部分时 partTag 会返回 ""，这里保持同样语义
        return partTag(of: stripped + ".mkv") ?? ""
    }

    /// 从文件名里认出电影**年份**（`七宗罪.2002.1080p`、`Se7en (1995)`、`【2002】`）。
    /// 认不出返回 nil（这种不和任何版本算同一版本，单独保留）。
    static func movieYear(in fileName: String) -> Int? {
        let stem = (fileName as NSString).deletingPathExtension
        guard let re = try? NSRegularExpression(pattern: #"(?<![0-9])(19[0-9]{2}|20[0-9]{2})(?![0-9])"#) else { return nil }
        let ms = re.matches(in: stem, range: NSRange(stem.startIndex..., in: stem))
        // 取最后一个：`2012.2009` 这种「片名本身就是年份」的，发行年份在后面
        for m in ms.reversed() {
            guard let r = Range(m.range(at: 1), in: stem), let y = Int(stem[r]) else { continue }
            return y
        }
        return nil
    }

    /// 从文件名里认出「这是第几部 / 哪一段」。
    /// 返回 `""`（没有部号，就是正片）、`"2"`、`"part1"`、`"上"` …
    /// 认不出来返回 nil。
    static func partTag(of fileName: String) -> String? {
        let stem = (fileName as NSString).deletingPathExtension
        let lower = stem.lowercased()
        // 上下集 / 前后篇
        for (key, label) in [("上集", "上"), ("下集", "下"), ("前篇", "前篇"), ("后篇", "后篇"),
                             ("part a", "上"), ("part b", "下")] where lower.contains(key) {
            return label
        }
        // cd1 / part2 / disc3 / pt4
        let patterns = [
            "(?i)\\b(cd|part|pt|disc|disk)[-_ .]?(\\d{1,2})\\b",
            "(?i)第\\s*(\\d{1,2})\\s*[部集]",
            "(?i)\\b(\\d{1,2})\\s*[部集]",
        ]
        for p in patterns {
            if let re = try? NSRegularExpression(pattern: p),
               let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) {
                let idx = m.numberOfRanges > 2 ? 2 : 1
                if let r = Range(m.range(at: idx), in: stem) { return String(stem[r]) }
            }
        }
        // 片名结尾的单个数（复仇者联盟 2 / 速度与激情9）——年份不算
        if let re = try? NSRegularExpression(pattern: "(?i)(?:^|[ ._-])(\\d{1,2})$"),
           let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let r = Range(m.range(at: 1), in: stem) {
            let n = Int(stem[r]) ?? 0
            if n > 0, !(n >= 1900 && n <= 2099) { return String(n) }
        }
        // 一个文件、又看不出部号 → 当正片
        return ""
    }

    /// 把一个「壳目录」里的视频收上来：子目录里的视频挪到剧名目录（按「剧名 s1eNN」改好名），
    /// 壳目录连同里面空掉的子目录一起删掉。
    /// 夸克分享经常整包转存，剧名目录下会挂一层「鬼丨谜D宫/」「G 鬼迷东宫」这种壳。
    @MainActor
    static func flattenIntoShow(dirURL: URL, sub: RemoteEntry, show: String,
                                username: String, password: String,
                                onlyIfFlat: Bool = true) async -> (moved: Int, removed: Int, deleted: Int) {
        lastFlattenDetails = []
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: cfg)
        let auth = "Basic \(Data("\(username):\(password)".utf8).base64EncodedString())"

        func list(_ u: URL) async -> [RemoteEntry] {
            (try? await WebDAV.list(url: u, username: username, password: password)) ?? []
        }
        let token = (try? await OpenListAPI.login(for: sub.url, username: username, password: password))
        // 所有 OpenList 调用都现登一次：登录是最便宜的一步，绝不因为拿不到 token 就整段摆烂
        func freshToken(_ u: URL) async -> String? {
            if let token { return token }
            return try? await OpenListAPI.login(for: u, username: username, password: password)
        }
        func move(_ src: URL, to name: String, into parent: URL) async -> Bool {
            guard let tk = await freshToken(src) else { return false }
            if (try? await OpenListAPI.moveAndRename(src, to: parent, newName: name, showName: show, token: tk)) != nil { return true }
            // 兜底：直接带新名字移动（有些版本反过来认这条路）
            return (try? await OpenListAPI.move(src, to: parent, newName: name, token: tk)) != nil
        }
        func removeDir(_ u: URL) async -> Bool {
            guard let tk = await freshToken(u) else { return false }
            return (try? await OpenListAPI.remove(u, token: tk)) != nil
        }
        _ = auth; _ = session


        // 1. 把壳目录里（最多 3 层）的视频/压缩包连同「它不在根上」这件事一起记下来。
        //    这里用 OpenList 的 /api/fs/list（每次都是实时的），WebDAV PROPFIND 会吃到缓存，
        //    刚搬完的文件有时候还显示在旧目录里，判断就会错。
        func entries(_ u: URL) async -> [(name: String, isDir: Bool, url: URL)] {
            if let tk = await freshToken(u) {
                let raw = await OpenListAPI.listDetailed(u, token: tk)
                return raw.map { ($0.name, $0.isDir, u.appendingPathComponent($0.name, isDirectory: $0.isDir)) }
            }
            return (await list(u)).map { ($0.name, $0.isDirectory, $0.url) }
        }
        var found: [(url: URL, name: String, nested: Bool)] = []
        var innerDirs: [URL] = []
        var frontier = [(url: sub.url, nested: false)]
        var depth = 0
        while !frontier.isEmpty && depth < 3 {
            var next: [(URL, Bool)] = []
            for (u, _) in frontier {
                for e in await entries(u) {
                    if e.isDir { next.append((e.url, true)) }
                    else if AppModel.isVideo(e.name) || e.name.lowercased().hasSuffix(".zip")
                        || isSubtitle(e.name) {
                        // 已经是「剧名 sXXeYY.ext」的文件说明整理过，不要再搬（搬了会因目标不存在而卡住）
                        if isAlreadyNormalized(e.name, show: show) { continue }
                        found.append((e.url, e.name, u.standardizedFileURL != sub.url.standardizedFileURL))
                    }
                }
            }
            innerDirs += next.map(\.0)
            frontier = next
            depth += 1
        }
        // 壳里只剩 3 个视频、没压缩包，但根目录里同一集的 mkv 体积更大（1080P 与更低码率的两份），
        // 这种「本集已经在根目录」的情况直接按重复处理：下面逐个处理时会删掉壳里那份。
        // 壳里还套着子目录（「种子点开保存即可观看/」「保存后直接解压即可/」这种）时，
        // found 里的文件都在第 2 层；下面照样会把它们提到剧名目录，
        // 提完再逐个检查空目录，最后整个壳删掉。所以这里不需要特殊处理。
        // 2. 挪到剧名目录下：视频 → `剧名 s01eNN.ext`，压缩包 → `剧名 s01eNN.zip`

        var taken = Set((await entries(dirURL)).map { $0.name })
        var deletedDuplicate = 0
        var movedNames: Set<String> = []
        var deletedNames: Set<String> = []
        found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // 先批量挪一遍（一次请求），剩下的再逐个处理（重复集、重名压缩包等）
        var moved = 0
        var batchPlan: [String: String] = [:]
        // 字幕：按 stem（去掉扩展名）跟视频配对，跟着视频一起改成同一个新名字。
        // 例：The.Strain.S01E01.mkv + The.Strain.S01E01.sup → 血族 s01e01.mkv + 血族 s01e01.sup
        var videoStemTargets: [String: String] = [:]        // 视频 stem → 新名字
        var videoEpisodeTargets: [Int: String] = [:]        // 季*1000+集 → 新名字（字幕兜底配对）
        for f in found where AppModel.isVideo(f.name) {
            let stem = (f.name as NSString).deletingPathExtension
            if let ep = AppModel.episodeNumber(f.name) {
                let season = AppModel.season(fromFileName: f.name) ?? 1
                let target = String(format: "%@ s%02de%02d", show, season, ep)
                videoStemTargets[stem.lowercased()] = target
                videoEpisodeTargets[season * 1000 + ep] = target
            }
        }
        /// 字幕找对应视频的新名字：先同名 stem，再按「季+集」兜底。
        func subtitleTarget(for name: String) -> String? {
            let stem = ((name as NSString).deletingPathExtension).lowercased()
            if let hit = videoStemTargets[stem] { return hit }
            guard let ep = AppModel.episodeNumber(name) else { return nil }
            let season = AppModel.season(fromFileName: name) ?? 1
            return videoEpisodeTargets[season * 1000 + ep]
        }
        // 字幕和视频“原名相同、只是后缀不同”——在搬动任何文件之前，先把它们配成一组：
        // 键 = 去掉后缀的完整原名（Calls.S01E01.2021.2160p…-年糕），
        // 同一个键里只要有视频，就把字幕跟着视频的新名字一起搬。
        // 以前是拿字幕去和“已经被搬走改名的视频”比，永远配不上。
        var stemToVideoTarget: [String: String] = [:]
        var stemHasVideo: Set<String> = []
        for f in found where AppModel.isVideo(f.name) {
            let stem = ((f.name as NSString).deletingPathExtension).lowercased()
            guard let ep = AppModel.episodeNumber(f.name) else { continue }
            let season = AppModel.season(fromFileName: f.name) ?? 1
            stemHasVideo.insert(stem)
            stemToVideoTarget[stem] = String(format: "%@ s%02de%02d", show, season, ep)
        }
        for (idx, f) in found.enumerated() {
            let ext = (f.name as NSString).pathExtension
            let season = AppModel.season(fromFileName: f.name) ?? 1
            let ep = AppModel.episodeNumber(f.name) ?? (idx + 1)
            if isSubtitle(f.name) {
                // 1) 原名完全相同（只差后缀）→ 直接用视频的新名字
                // 2) 否则按「季+集」找同一集的视频
                let stem = ((f.name as NSString).deletingPathExtension).lowercased()
                let base: String?
                if let hit = stemToVideoTarget[stem] {
                    base = hit
                } else {
                    base = subtitleTarget(for: f.name)
                }
                guard let base else {
                    logError("【壳】\(f.name) 是字幕，但这一集没有视频可配，先留着")
                    continue
                }
                let target = base + ".\(ext)"
                if !taken.contains(target), target != f.name { batchPlan[f.name] = target }
                continue
            }
            let isZipFile = ext.lowercased() == "zip"
            let hasEp = AppModel.episodeNumber(f.name) != nil || isZipFile
            // 认不出集号的视频不再硬搬：搬上去也没法改成 `剧名 s01eNN`，
            // 以前就是这么搬上来一个原名文件，然后报「没有新视频」。
            if !hasEp && AppModel.isVideo(f.name) {
                logError("【壳】\(sub.name)/\(f.name) 认不出集号，留在壳里等下次（不搬、不改名）")
                continue
            }
            let target = hasEp
                ? String(format: "%@ s%02de%02d", show, season, ep) + (ext.isEmpty ? "" : ".\(ext)")
                : f.name
            if !taken.contains(target), target != f.name { batchPlan[f.name] = target }
        }
        if !batchPlan.isEmpty, let tk = await freshToken(sub.url),
           (try? await OpenListAPI.moveBatch(Array(batchPlan.keys), from: sub.url, to: dirURL,
                                             renames: batchPlan, token: tk)) != nil {
            moved += batchPlan.count
            for (n, t) in batchPlan {
                movedNames.insert(n); taken.insert(t)
                lastFlattenDetails.append("\(sub.name)/\(n) → \(t)")
            }
            found = found.filter { batchPlan[$0.name] == nil }
            logError("【壳】\(sub.name) 批量搬运 \(batchPlan.count) 个文件")
        }
        for (idx, f) in found.enumerated() {
            let ext = (f.name as NSString).pathExtension
            let season = AppModel.season(fromFileName: f.name) ?? 1
            let epNo = AppModel.episodeNumber(f.name) ?? (idx + 1)
            let isZip = ext.lowercased() == "zip"
            if isSubtitle(f.name) {
                guard let base = subtitleTarget(for: f.name) else { continue }
                let target = base + ".\(ext)"
                if taken.contains(target) { continue }          // 已有同名字幕，壳里这份跳过
                let okSub = await move(f.url, to: target, into: dirURL)
                if okSub {
                    moved += 1; taken.insert(target); movedNames.insert(f.name)
                    lastFlattenDetails.append("\(sub.name)/\(f.name) → \(target)")
                }
                continue
            }
            // 有集号才按 `剧名 s01eNN` 命名；认不出集号的（种子/说明/花絮）保留原名
            let hasEpisode = AppModel.episodeNumber(f.name) != nil || isZip
            let target = hasEpisode
                ? String(format: "%@ s%02de%02d", show, season, epNo) + (ext.isEmpty ? "" : ".\(ext)")
                : f.name
            let token = await freshToken(f.url)
            if taken.contains(target), !isZip {
                // 根目录已有这一集同清晰度的文件：壳里这份是重复（码率不同也删，只留根目录那份）
                if await removeDir(f.url) {
                    moved += 1; deletedDuplicate += 1; deletedNames.insert(f.name)
                } else {
                    logError("【壳】重复集删除失败：\(f.name)")
                }
                continue
            }
            if taken.contains(target), isZip {
                // 压缩包重名：挪成「剧名 s01eNN (2).zip」，绝不删用户还没解压的片子
                if let token, (try? await OpenListAPI.move(f.url, to: dirURL, newName: uniqueName(base: target, taken: taken), token: token)) != nil {
                    moved += 1
                }
                continue
            }
            if taken.contains(target) {
                // 视频重名：壳里这份是重复集，删掉（只用根目录那份，两个都留就是浪费空间）
                if await removeDir(f.url) {
                    moved += 1; deletedDuplicate += 1; deletedNames.insert(f.name)
                } else {
                }
                continue
            }
            let ok = await move(f.url, to: target, into: dirURL)
            if !ok {
                // 移动失败（夸克/OpenList 403 等）：如果目标已经存在，说明这一集是重复的，删掉副本；
                // 否则保留在原地等下次，绝不直接删。
                let root = Set((await entries(dirURL)).map { $0.name })
                if root.contains(target) {
                    if await removeDir(f.url) { moved += 1; deletedDuplicate += 1; deletedNames.insert(f.name) }
                } else {
                    logError("【壳】\(f.name) 没搬走，保留待下次（目标不存在）")
                }
                continue
            }
            if ok {
                moved += 1; taken.insert(target); movedNames.insert(f.name)
                lastFlattenDetails.append("\(sub.name)/\(f.name) → \(target)")
            } else {
                // 移动失败：再查一次这些文件是不是已经不在壳里了（可能搬成功了只是返回失败）
                let still = Set((await entries(sub.url)).map { $0.name })
                if !still.contains(f.name) {
                    moved += 1; taken.insert(target); movedNames.insert(f.name)
                    lastFlattenDetails.append("\(sub.name)/\(f.name) → \(target)")
                }
                else if taken.contains(target) {
                    // 目标确实已存在 → 这份是重复，删掉
                    if await removeDir(f.url) { moved += 1; deletedDuplicate += 1; deletedNames.insert(f.name) }
                } else {
                    logError("【壳】\(f.name) 没搬走也没重复，保留等下次")
                }
            }
            _ = token
        }
        // 壳里一个能搬的都没有（比如之前那次已经搬空、只剩空目录或一张说明图）：
        // 以前这里直接 return，空壳就永远留在剧名目录里了。
        // 现在照样往下走：空壳删掉，只剩不重要的杂图的壳也删掉；不确定的保留。
        if moved == 0 {
            let left = await entries(sub.url)
            let leftVideosOrZips = left.filter {
                !$0.isDir && (AppModel.isVideo($0.name) || $0.name.lowercased().hasSuffix(".zip"))
            }
            if leftVideosOrZips.isEmpty {
                var innerEmpty = true
                for e in left where e.isDir {
                    let inside = await entries(e.url)
                    if !inside.isEmpty { innerEmpty = false; break }
                }
                if innerEmpty {
                    // 空壳（或里面只剩空目录）：整个删掉
                    if await removeDir(sub.url) {
                        logError("【壳】\(sub.name) 是空的，已删掉")
                        return (0, 1, 0)
                    }
                    return (0, 0, 0)
                }
                // 只剩图片/文本这类杂项：壳里已经没有视频，一律清掉（不留空壳/杂项壳）
                if await removeDir(sub.url) {
                    logError("【壳】\(sub.name) 里只剩 \(left.count) 个杂项，没有视频，已清掉")
                    return (0, 1, 0)
                }
            }
            return (0, 0, 0)
        }

        // 3. 硬校验：每一个上来的文件都必须能在剧名目录里看到，否则宁可不删壳。
        //    （以前没校验，搬失败的文件跟着壳一起被删了，直接丢了 24 集。）
        let nowAtRoot = Set((await entries(dirURL)).map { $0.name })
        // 刚搬成功的文件名都记在 movedNames 里；重复删除的记为 deletedNames。
        // 只有「每个文件要么已在根目录、要么是主动删掉的重复」才允许删壳。
        let verified = found.allSatisfy { f in
            if movedNames.contains(f.name) || deletedNames.contains(f.name) { return true }
            if isSubtitle(f.name) {
                // 字幕：只要对应的视频目标名存在就算搬到位（字幕本名在根目录出现同样算）
                if nowAtRoot.contains(f.name) { return true }
                if let base = subtitleTarget(for: f.name),
                   nowAtRoot.contains(base + "." + (f.name as NSString).pathExtension) { return true }
                return false
            }
            let ext = (f.name as NSString).pathExtension
            let season = AppModel.season(fromFileName: f.name) ?? 1
            let ep = AppModel.episodeNumber(f.name) ?? 0
            let base = String(format: "%@ s%02de%02d", show, season, ep)
            return nowAtRoot.contains(ext.isEmpty ? base : "\(base).\(ext)")
        }
        _ = deletedDuplicate
        guard verified else {
            logError("【壳】\(sub.name)：有文件没搬到位，壳目录保留不删")
            return (moved, 0, deletedDuplicate)
        }
        // 壳里还剩东西（别的剧集/压缩包）就保留，只删空壳（列表滞后会自动重试）
        var removed = 0
        if await TimedRename.removeDirIfEmpty(sub.url, username: username, password: password) {
            removed = 1
        } else {
            let leftovers = await entries(sub.url)
            logError("【壳】\(sub.name) 里还剩 \(leftovers.count) 项（\(leftovers.prefix(3).map(\.name).joined(separator: "、")))），保留")
        }
        return (moved, removed, deletedDuplicate)
    }

    /// 文件名里的集号（公开给 RenameFeature 用）。
    static func episodeNumber(from fileName: String) -> Int? {
        let stem = (fileName as NSString).deletingPathExtension
        // 大小写都要认：`s1e08` 和 `S01E08` 是同一集。
        // 以前只写 `[Ss]\d+E`，小写 e 直接漏掉 → `铁拳教育s1e08.mkv` 认不出集号，
        // 去重器却认得，于是改名器把它当「无集号文件」放着，去重时又按第 8 集处理，两头对不上。
        if let re = try? NSRegularExpression(pattern: #"[Ss](\d{1,2})[Ee](\d{1,4})"#),
           let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let r = Range(m.range(at: 2), in: stem), let n = Int(stem[r]), n > 0 {
            return n
        }
        if let re = try? NSRegularExpression(pattern: #"(?i)\bEP?\s*(\d{1,4})\b"#),
           let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let r = Range(m.range(at: 1), in: stem), let n = Int(stem[r]), n > 0 { return n }
        if let re = try? NSRegularExpression(pattern: #"第\s*(\d{1,4})\s*[集话話]"#),
           let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let r = Range(m.range(at: 1), in: stem), let n = Int(stem[r]), n > 0 { return n }
        // 「数字 + 繁/简/国/粤/字」字幕标记：`11繁.mp4` = 第 11 集、`繁2.mkv` = 第 2 集。
        // 用户原话：「繁1就是第一集，繁2就是第二集」。数字才是集号，繁/简是字幕标记。
        // 必须放在下面的「开头纯数字 + 分隔符」规则之前：`11繁` 数字后紧跟汉字，普通规则认不出。
        if let re = try? NSRegularExpression(pattern: #"(?:^|[\s\[【(（_\-])0*(\d{1,4})\s*[繁简国粤字]"#),
           let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let r = Range(m.range(at: 1), in: stem), let n = Int(stem[r]), n > 0 { return n }
        if let re = try? NSRegularExpression(pattern: #"^[繁简国粤字]体?\s*0*(\d{1,4})(?!\d)"#),
           let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let r = Range(m.range(at: 1), in: stem), let n = Int(stem[r]), n > 0 { return n }
        if let re = try? NSRegularExpression(pattern: #"^0*(\d{1,4})\s*[.\s\-]"#),
           let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let r = Range(m.range(at: 1), in: stem), let n = Int(stem[r]), n > 0 { return n }
        return nil
    }

    /// 文件名里有没有汉字。同一集有多份时用它排第一优先：**中文名优先**。
    ///
    /// 用户的规则（原话）：「不是英文优先，是中文优先」。
    /// 原因：英文名基本都是 `Treasure.Educate.S01E08…` 这种原盘/搬运名，
    /// 中文名（`铁拳教育s1e08.mkv`）才是整理过的；两边同属第 8 集时留中文那份，
    /// 体积大小只在**同语种之间**才比。
    static func hasHan(_ name: String) -> Bool {
        name.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
    }

    /// 同一集里谁的排序更靠前（返回值越大越该留）。
    ///
    /// 用户最新规则（原话）：「去重，保存文件最大的一个」。
    /// 所以第一优先级改为**体积大**：同集的几份里留文件最大的那份（通常就是码率/画质最高的）。
    /// 体积相同才依次比：中文名 > 英文名、画质高 > 低、名字字典序（只作同大小的并列裁决）。
    /// 以前是「中文名优先、哪怕它小一点」，现在按用户要求改成体积优先。
    static func preferKeep(_ a: RemoteEntry, over b: RemoteEntry) -> Bool {
        if a.size != b.size { return a.size > b.size }
        let ha = hasHan(a.name), hb = hasHan(b.name)
        if ha != hb { return ha }
        let qa = qualityRank(a.name), qb = qualityRank(b.name)
        if qa != qb { return qa > qb }
        return a.name < b.name
    }

    /// 从文件名里认出清晰度后缀（`-4K`、`-HDR`、`-1080P`…），用来区分同一集的不同版本。
    /// 画质优先级（越大越好）：4K/2160p/UHD > 1080P > 720P > 其它/未标注。
    /// 同一集有多份时按它排序，保留等级最高的那份（4K 留着，1080P 删掉）。
    static func qualityRank(_ fileName: String) -> Int {
        let n = fileName.lowercased()
        if n.contains("2160") || n.contains("4k") || n.contains("uhd") || n.contains("臻彩") { return 4 }
        if n.contains("1080") { return 3 }
        if n.contains("720") { return 2 }
        if n.contains("hdr") || n.contains("remux") { return 4 }
        return 1
    }

    /// 画质后缀：**空字符串**。
    ///
    /// 用户把规则说了很多遍：
    ///   `完美世界 269-4K.高码率.mp4` → `完美世界 s01e269.mp4`
    /// 4K / 高码率 / HDR / 1080P 这些是画质标记，一律不要带进名字。
    /// 同一个剧集目录里如果同时有 4K 和 1080P，只留体积最大的那份（见上方的去重逻辑）。
    static func qualitySuffix(_ fileName: String, show: String, season: Int, episode: Int) -> String {
        ""
    }

    /// 剧集处理结果的一行总结（processSeries 的出口）。
    private static func finishSeriesReport(show: String, rn: Int, sk: Int, rm: Int, det: [String]) -> String {
        var ex: [String] = []
        if rm > 0 { ex.append("删除同集重复 \(rm) 个") }
        let exMsg = ex.isEmpty ? "" : "，" + ex.joined(separator: "，")
        // 每条改名都写出来（原来只截前 15 条，用户看不到完整清单）。
        // 字幕改名也在 det 里：即使视频都是规范名，字幕改动也要让用户看见。
        let detText = det.isEmpty ? "" : "\n" + det.map { "  " + $0 }.joined(separator: "\n")
        if rn == 0 {
            if sk > 0 { return "\(show)：本剧 \(sk) 个视频已全部符合改名格式，已跳过\(exMsg)" + detText }
            if !det.isEmpty { return "\(show)：没有视频要改名\(exMsg)" + detText }
            return "\(show)：没有新视频，已跳过\(exMsg)"
        }
        return "\(show)：改名 \(rn) 个，跳过已规范 \(sk) 个\(exMsg)" + detText
    }

    /// 只做「根目录里散着的视频 + 季子目录里的视频」改名，不碰壳目录。
    /// 壳目录搬完后再调一次，保证刚搬上来的文件一定被改名。
    @MainActor
    static func processSeriesPass(url: URL, show: String, davBase: URL, username: String, password: String)
        async -> (renamed: Int, skipped: Int, removed: Int, details: [String]) {
        let entries = (try? await WebDAV.list(url: url, username: username, password: password)) ?? []
        let videos = entries.filter { !$0.isDirectory && AppModel.isVideo($0.name) }
        var rn = 0, sk = 0, rm = 0
        var det: [String] = []
        if !videos.isEmpty {
            _ = await rename(list: videos, show: show, season: 1, username: username, password: password)
            rn += lastRenamedThisCall; sk += lastSkipped; rm += lastRemovedThisCall; det += lastDetails
        }
        for d in entries where d.isDirectory {
            guard let season = AppModel.seasonNumberInName(d.name) else { continue }
            _ = await renameInSeasonDir(dirURL: d.url, show: show, seasonOverride: season,
                                        username: username, password: password, davBase: davBase, depth: 0)
            rn += lastRenamedThisCall; sk += lastSkipped; rm += lastRemovedThisCall; det += lastDetails
        }
        return (rn, sk, rm, det)
    }



/// 把字幕改成和同目录里视频完全同名的名字。
/// 字幕去掉后缀后和某个视频完全相同 → 用视频的名字；
/// 视频已规范化（剧名 s01e01.mkv）时，字幕按「季+集」跟着同一集的视频。
@MainActor
@discardableResult
static func renameSubtitlesToMatchVideos(dirURL: URL, show: String, username: String, password: String) async -> Int {
    lastSubtitleDetails = []
    let entries = (try? await WebDAV.list(url: dirURL, username: username, password: password)) ?? []
    let videos = entries.filter { !$0.isDirectory && AppModel.isVideo($0.name) }
    let subs = entries.filter { !$0.isDirectory && isSubtitle($0.name) }
    guard !videos.isEmpty, !subs.isEmpty else { return 0 }
    var stemToVideo: [String: String] = [:]
    var epToVideo: [Int: String] = [:]
    for v in videos {
        let stem = (v.name as NSString).deletingPathExtension
        stemToVideo[stem.lowercased()] = stem
        if let ep = AppModel.episodeNumber(v.name) {
            let se = AppModel.season(fromFileName: v.name) ?? 1
            epToVideo[se * 1000 + ep] = stem
        }
    }
    var fixed = 0
    for subEntry in subs {
        let ext = (subEntry.name as NSString).pathExtension
        let stem = (subEntry.name as NSString).deletingPathExtension
        var wanted: String? = stemToVideo[stem.lowercased()]
        if wanted == nil, let ep = AppModel.episodeNumber(subEntry.name) {
            let se = AppModel.season(fromFileName: subEntry.name) ?? 1
            wanted = epToVideo[se * 1000 + ep]
        }
        guard let base = wanted else { continue }
        let target = base + "." + ext
        if subEntry.name == target { continue }
        // 每个文件单独取 token：以前只取一次、还是可选值直接塞进调用里，
        // 内核在拼接描述时崩过一次（EXC_BAD_ACCESS in CFString），这里改成先拿明确的字符串
        guard let tk = (try? await OpenListAPI.login(for: subEntry.url, username: username, password: password)), !tk.isEmpty else {
            logError("字幕改名跳过（取不到 token）：\(subEntry.name)")
            continue
        }
        do {
            try await OpenListAPI.rename(subEntry.url, toName: target, token: tk)
            fixed += 1
            lastSubtitleDetails.append("\(subEntry.name) → \(target)")
            logError("字幕改名：\(subEntry.name) → \(target)")
        } catch {
            logError("字幕改名失败 \(subEntry.name)：\(error.localizedDescription)")
        }
    }
    return fixed
}

/// 目录是不是空的（列表有滞后时重试几次），空就删掉。
/// 夸克的文件列表会慢一两秒才反映「文件已经被搬走」，直接判空删除常常失败，
/// 结果就是季文件夹搬空了却一直挂在剧名目录里（用户看到的就是 s01/s02 空文件夹）。
@MainActor
static func removeDirIfEmpty(_ url: URL, username: String, password: String, attempts: Int = 4) async -> Bool {
    for attempt in 0..<attempts {
        let left = (try? await WebDAV.list(url: url, username: username, password: password)) ?? []
        if left.isEmpty, let tk = try? await OpenListAPI.login(for: url, username: username, password: password) {
            if (try? await OpenListAPI.remove(url, token: tk)) != nil { return true }
        }
        if attempt < attempts - 1 { try? await Task.sleep(nanoseconds: 1_200_000_000) }
    }
    return false
}

/// 文件名是否已经是规范格式：`剧名 s01e01.ext`。
static func isAlreadyNormalized(_ name: String, show: String) -> Bool {
    let stem = (name as NSString).deletingPathExtension
    let esc = NSRegularExpression.escapedPattern(for: show.trimmingCharacters(in: .whitespaces))
    let pattern = "^\\s*" + esc + "\\s*[sS]\\d{1,2}[eE]\\d{1,4}\\s*$"
    guard let re = try? NSRegularExpression(pattern: pattern) else { return false }
    return re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) != nil
}

/// 字幕/外挂附件：跟着同名视频一起改名（.sup 蓝光字幕、.ass/.srt 常见格式）。
static func isSubtitle(_ name: String) -> Bool {
    let ext = (name as NSString).pathExtension.lowercased()
    return ["sup", "ass", "srt", "ssa", "vtt", "sub", "idx"].contains(ext)
}

    /// 清理剧名目录下「已经没有任何视频」的子目录（递归检查子层），
    /// 解决「删掉的文件夹/空壳又留在那里」的问题。只删空目录或不含视频的目录，不动任何文件。
    @MainActor
    @discardableResult
    static func purgeEmptyDirs(under dirURL: URL, username: String, password: String, depth: Int = 0) async -> Int {
        guard depth < 3 else { return 0 }
        let entries = (try? await WebDAV.list(url: dirURL, username: username, password: password)) ?? []
        var removed = 0
        for d in entries where d.isDirectory {
            let inner = (try? await WebDAV.list(url: d.url, username: username, password: password)) ?? []
            let hasVideo = inner.contains { !$0.isDirectory && AppModel.isVideo($0.name) }
            if !hasVideo {
                // 先递归清子层；子层清完仍然没有视频 → 整个目录删掉
                _ = await purgeEmptyDirs(under: d.url, username: username, password: password, depth: depth + 1)
                let after = (try? await WebDAV.list(url: d.url, username: username, password: password)) ?? []
                let stillHasVideo = after.contains { !$0.isDirectory && AppModel.isVideo($0.name) }
                if !stillHasVideo, after.isEmpty,
                   let tk = try? await OpenListAPI.login(for: d.url, username: username, password: password) {
                    if (try? await OpenListAPI.remove(d.url, token: tk)) != nil {
                        removed += 1
                        logError("清理空目录：\(d.name)")
                    }
                }
            }
        }
        return removed
    }

    @MainActor
    static func processSeries(url: URL, show: String, davBase: URL, username: String, password: String) async -> String {
        var rn = 0, sk = 0, rm = 0
        var det: [String] = []

        let entries = (try? await WebDAV.list(url: url, username: username, password: password)) ?? []
        let directVideos = entries.filter { !$0.isDirectory && AppModel.isVideo($0.name) }
        let subDirs = entries.filter { $0.isDirectory }

        // 字幕：根目录里已经规范化的视频（血族 s01e01.mkv）配同名的字幕，
        // 把「原名同源的字幕」改成和视频一致的名字。
        await renameSubtitlesToMatchVideos(dirURL: url, show: show, username: username, password: password)
        det.append(contentsOf: lastSubtitleDetails)

        // 第一层视频：没有季标记 → 第 1 季
        if !directVideos.isEmpty {
            let r = await rename(list: directVideos, show: show, season: 1, username: username, password: password)
            rn += lastRenamedThisCall; sk += lastSkipped; rm += lastRemovedThisCall; det += lastDetails
            _ = r
        }

        // ===== 不建季文件夹 =====
        // 用户明确要求：子文件夹里的文件改完名，**全部移动到这个剧名文件夹里**，
        // 不许再建 s02/ s03/ 之类的季文件夹把文件放回去。
        // 季号只体现在文件名上（血族 s02e01.mkv），目录结构永远只有一层。
        let reprinted = (try? await WebDAV.list(url: url, username: username, password: password)) ?? []
        for d in reprinted where d.isDirectory {
            // 同名嵌套文件夹（骇人来电(2021)/骇人来电(2021)/）不在这里处理：
            // 以前把它的内容搬上来、再判空删除，结果把整理好的剧集目录删掉了。
            //
            // 但季/部文件夹（`【第一季】蓝光原盘…`、`第2部`、`s02`）名字里的「剧名」也常常
            // 和 show 一样，以前被这条判断挡掉 → 里面的文件永远留在子文件夹里。
            // 现在先认季：认得出是季/部文件夹就必须搬上去并删空目录。
            let isSeasonDir = ManualOrganize.folderSeason(d.name) != nil
            if cleanShow(d.name) == cleanShow(show), !isSeasonDir { continue }
            let inside = (try? await WebDAV.list(url: d.url, username: username, password: password)) ?? []
            var movedUp = 0
            for v in inside where !v.isDirectory {
                // 只搬视频和字幕；其他（说明、图片、压缩包）原地不动
                guard AppModel.isVideo(v.name) || isSubtitle(v.name) else { continue }
                // 已经是规范名的（剧名 s01e01.mkv）不用再搬
                if isAlreadyNormalized(v.name, show: show) {
                    if await moveItem(v.url, toName: v.name, in: url, username: username, password: password) { movedUp += 1 }
                    continue
                }
                // 名字不规范：先按规则改名再搬
                guard let ep = AppModel.episodeNumber(v.name) else { continue }
                let se = AppModel.season(fromFileName: v.name) ?? AppModel.seasonNumberInName(d.name) ?? 1
                let ext = (v.name as NSString).pathExtension
                let newName = String(format: "%@ s%02de%02d", show, se, ep) + (ext.isEmpty ? "" : ".\(ext)")
                if await moveItem(v.url, toName: newName, in: url, username: username, password: password) {
                    movedUp += 1
                }
            }
            if movedUp > 0 {
                logError("\(show)：把「\(d.name)」里的 \(movedUp) 个文件改名后收进剧名目录")
                det.append("「\(d.name)」上移 \(movedUp) 个文件")
            }
            // 搬空后删掉这个子文件夹（只在确实空了的时候；列表滞后会自动重试）
            if await removeDirIfEmpty(d.url, username: username, password: password) {
                logError("\(show)：删除已搬空的文件夹「\(d.name)」")
                det.append("删除空文件夹「\(d.name)」")
            }
        }

        // 压缩包延后处理用的清单（勾选"跳过压缩包"时为空）
        var archiveJobs: [(dirURL: URL, dirName: String, season: Int)] = []
        // 资源中心那边设了「不存压缩包」：这里把这些 zip 清掉（只在资源中心自己的判断里生效）
        var strayArchives = entries.filter { !$0.isDirectory && TransferService.isArchive($0.name) }

        for d in subDirs {
            let dirName = d.name
            // 季目录（s02/、【第二季】…）里的文件，季号以目录名为准，
            // 免得文件名里没写季号时被当成第一季、和第一季的同集号撞车。
            let season = AppModel.seasonNumberInName(dirName) ?? AppModel.season(fromFileName: dirName) ?? 1


            // 只要子目录名不像季（Season 01 / 第2季），就是夸克整包转存下来的「壳」
            // （「鬼丨谜D宫/」「J 糘唫釵 [全30集]/」）：把里面的视频收上来，
            // 按文件名里的真实季号（S01E01 = 第 1 季）改名，壳空了就删掉。
            // 不这么做，壳里的第 1 集永远改不成（以前还会被认成「第 30 季」）。
            // 同名嵌套文件夹（骇人来电(2021)/骇人来电(2021)/）不是“壳”，不能当壳清空：
            // 以前它被当壳处理，结果把已经整理好的剧集文件夹整个删掉了。
            let isSameNameNest = cleanShow(dirName) == cleanShow(show)
            // 已经有规范名的文件（剧名 s01e01.mkv）说明这一层已整理过，不需要再搬。
            if AppModel.seasonNumberInName(dirName) == nil && !isSameNameNest {
                // 先把壳里的文件**按真实集号改名**，再搬上来：搬的时候就已经是 `剧名 s01e01`，
                // 不会再出现「搬上来了但还是原名、而且报没有新视频」的情况。
                let flat = await flattenIntoShow(dirURL: url, sub: d, show: show,
                                                 username: username, password: password)
                det.append(contentsOf: lastFlattenDetails)
                if flat.moved > 0 || flat.removed > 0 {
                    logError("\(show)：把 \(flat.moved) 个视频从「\(dirName)」改名后挪到剧名目录（重复删除 \(flat.deleted) 个），删掉空壳 \(flat.removed) 个")
                }
                // 搬完再对这一部扫一遍：兜底把根目录里还不在规范里的文件改掉，让推送反映真实结果
                let rr = await processSeriesPass(url: url, show: show, davBase: davBase,
                                                 username: username, password: password)
                rn += rr.renamed; sk += rr.skipped; rm += rr.removed; det += rr.details
                continue
            }

            // 先处理视频：mp4/mkv 优先，不受压缩包影响
            let r = await renameInSeasonDir(dirURL: d.url, show: show, seasonOverride: season, username: username, password: password,
                                            davBase: davBase, depth: 0)
            // renameInSeasonDir 已把多层递归的统计累加好，这里直接取
            rn += lastRenamedThisCall; sk += lastSkipped; rm += lastRemovedThisCall; det += lastDetails
            _ = r

            // 记录有 zip 的目录，等这一轮所有视频改完再统一处理
            if let listed = try? await WebDAV.list(url: d.url, username: username, password: password) {
                let zips = listed.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".zip") }
                if !zips.isEmpty {
                    if skipArchivesRuntime {
                        // 勾选了"跳过压缩包"：完全不动，连下载都不做
                        logError("\(show)：\(dirName) 有 \(zips.count) 个压缩包，已按设置跳过（不下载/不解压/不上传）")
                    } else {
                        archiveJobs.append((d.url, dirName, season))
                    }
                }
            }
        }

        // ===== 视频全部改完后，才处理压缩包 =====
        // 「不存压缩包」：剧名目录下散着的 zip 一律清掉（用户要求：资源中心里 zip 跳过、不管）
        if TransferService.skipArchivesInResourceCenter, !strayArchives.isEmpty {
            let tk = try? await OpenListAPI.login(for: url, username: username, password: password)
            for z in strayArchives {
                if let tk, (try? await OpenListAPI.remove(z.url, token: tk)) != nil { }
            }
            logError("\(show)：跳过压缩包模式，清掉 \(strayArchives.count) 个 zip")
            det.append("清掉压缩包 \(strayArchives.count) 个（设置里「不存压缩包」）")
            strayArchives.removeAll()
        }

        if !skipArchivesRuntime, !archiveJobs.isEmpty {
            for job in archiveJobs {
                logError("\(show)：开始解压导入 \(job.dirName) 的压缩包（视频已先处理完）")
                _ = await ArchiveImport.run(dirURL: job.dirURL, show: show, season: max(1, job.season),
                                            username: username, password: password, deleteZip: true, progress: { _ in })
                // 解压出来的视频再走一遍改名
                let rr = await renameInSeasonDir(dirURL: job.dirURL, show: show, seasonOverride: job.season,
                                                  username: username, password: password, davBase: davBase, depth: 0)
                rn += lastRenamedThisCall; sk += lastSkipped; rm += lastRemovedThisCall; det += lastDetails
                _ = rr
            }
        }

        let purged = await purgeEmptyDirs(under: url, username: username, password: password)
        if purged > 0 { det.append("清理空目录 \(purged) 个") }
        return finishSeriesReport(show: show, rn: rn, sk: sk, rm: rm, det: det)
    }

    /// 直接处理一个 Season 目录（剧名由上层传入）
    @MainActor
    /// 处理一个季目录。若这一层没有视频但有子目录（例如
    /// 「第1~5季合集/第1季/视频」这种三层结构），继续往下递归，
    /// 季号仍取最近一层能识别出季名的目录名。
    static func renameInSeasonDir(dirURL: URL, show: String, seasonOverride: Int, username: String, password: String,
                                  davBase: URL? = nil, depth: Int = 0) async -> (Int, Int) {
        guard let vids = try? await WebDAV.list(url: dirURL, username: username, password: password) else { return (0, 0) }
        let videos = vids.filter { !$0.isDirectory && AppModel.isVideo($0.name) }
        // 工具生成的 .nfo（tvshow.nfo / season.nfo）是垃圾：刮削器没有本地（OpenList 带不上），
        // 留在目录里只会变成 tvshow(1).nfo、(2)… 一串重复。gif/posters 之外的 nfo 直接清掉。
        for f in vids where !f.isDirectory && (f.name as NSString).pathExtension.lowercased() == "nfo" {
            if let tk = try? await OpenListAPI.login(for: f.url, username: username, password: password) {
                _ = try? await OpenListAPI.remove(f.url, token: tk)
            }
        }

        // 这一层有视频 → 正常处理
        if !videos.isEmpty {
            let fromFile = videos.compactMap { AppModel.season(fromFileName: $0.name) }.first
            let season = max(1, fromFile ?? seasonOverride)
            return await rename(list: videos, show: show, season: season, username: username, password: password)
        }

        // 这一层没视频：可能是三层结构，继续往下找。
        // 限制递归深度，避免异常目录结构导致无限下钻。
        let subs = vids.filter { $0.isDirectory }
        guard !subs.isEmpty, depth < 3 else { return (0, 0) }

        var totalOK = 0, totalFail = 0
        var sumRenamed = 0, sumSkipped = 0, sumRemoved = 0
        var allDetails: [String] = []
        for sub in subs {
            // 子目录名能识别出季号就用它，否则沿用上一层的季号
            // 子目录名里带「共30集/1080P/4K/全」这类字样时不能当季号用
            // （"J 糘唫釵 [全30集]" 会被认成第 30 季，整个季号就错了）
            let looksLikeCount = sub.name.range(of: #"(?i)(共|全)\s*\d+\s*[集话話]|\d+\s*[集话話]|\b\d{3,4}[pP]\b|4K|HDR"#,
                                                options: .regularExpression) != nil
            let subSeason = (looksLikeCount ? nil : AppModel.seasonNumberInName(sub.name)) ?? seasonOverride
            let r = await renameInSeasonDir(dirURL: sub.url, show: show, seasonOverride: subSeason,
                                            username: username, password: password,
                                            davBase: davBase, depth: depth + 1)
            totalOK += r.0; totalFail += r.1
            // rename() 每次调用会重置统计变量，这里逐层累加，保证父层拿到完整数字
            sumRenamed += lastRenamedThisCall
            sumSkipped += lastSkipped
            sumRemoved += lastRemovedThisCall
            allDetails += lastDetails
        }
        lastRenamedThisCall = sumRenamed
        lastSkipped = sumSkipped
        lastRemovedThisCall = sumRemoved
        lastDetails = allDetails
        return (totalOK, totalFail)
    }

    /// 对一批视频改名：同一集只保留最大的（同大小保留最新的），其余删除
    @MainActor
    private static func rename(list videos: [RemoteEntry], show: String, season: Int,
                                username: String, password: String) async -> (Int, Int) {
        var details: [String] = []
        var skippedCount = 0
        var renamedCount = 0
        var removedCount = 0
        var skippedNames: [String] = []
        defer {
            lastSkipped = skippedCount
            lastRenamedThisCall = renamedCount
            lastRemovedThisCall = removedCount
            lastDetails = details
            lastSkippedNames = skippedNames
        }
        // 跳过上一版留下的占位文件（单独清理）
        // 太小的视频（< 400MB）不参与改名：它们是短剧/片段，不是正片集。
        // 用户的要求：「400mb 以下别收录」。改名器不去动它们，
        // 转存后的清理（TransferService.tidy）会把它们删掉。
        let candidates = videos.filter { v in
            if v.name.hasPrefix("_待清理_") { return false }
            if TransferService.isTooSmall(v.name, size: Int64(v.size)) { return false }
            return true
        }
        guard !candidates.isEmpty else { return (0, 0) }
        guard let token = try? await OpenListAPI.login(for: candidates[0].url, username: username, password: password) else { return (0, 0) }

        // 按「季 + 集」分组：同一季的同一集只留一个。
        // 以前只按集号分组，第一季 E01 和第二季 E01 被当成同一集互删，
        // 这就是「第二季、第三季整季被删掉」的根源。季号不同绝不合并。
        struct SeasonEpisode: Hashable { let season: Int; let episode: Int }
        var groups: [SeasonEpisode: [RemoteEntry]] = [:]
        var unknown: [RemoteEntry] = []
        for v in candidates {
            guard let ep = AppModel.episodeNumber(v.name) else { unknown.append(v); continue }
            let se = AppModel.season(fromFileName: v.name) ?? season
            groups[SeasonEpisode(season: se, episode: ep), default: []].append(v)
        }
        _ = 0

        // 安全阀：如果绝大多数文件都挤在同一个集号上，说明集号解析不可信
        // （例如 2015.EP01…EP89 全被解析成 2015，会把 88 个文件当重复删掉）。
        // 这种情况一律不删，改成按文件名顺序连续编号。
        if candidates.count >= 4, let biggest = groups.max(by: { $0.value.count < $1.value.count }),
           biggest.value.count * 2 > candidates.count {
            logError("\(show)：集号解析异常（\(candidates.count) 个文件里有 \(biggest.value.count) 个被判为第 \(biggest.key) 集），改为按顺序编号，不删除任何文件")
            let ordered = candidates.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            var n = 0
            for v in ordered {
                n += 1
                let ext = (v.name as NSString).pathExtension
                let target = "\(show) s\(String(format: "%02d", season))e\(String(format: "%02d", n))" + (ext.isEmpty ? "" : ".\(ext)")
                if v.name == target { skippedCount += 1; if skippedNames.count < 30 { skippedNames.append(v.name) }; continue }
                do {
                    try await OpenListAPI.rename(v.url, toName: target, token: token)
                    renamedCount += 1
                    details.append("\(v.name) → \(target)")
                } catch {
                    logError("\(v.name) -> \(target) 失败：\(error.localizedDescription)")
                }
            }
            return (renamedCount, 0)
        }
        var ok = 0, fail = 0, removed = 0
        for (se, allInEp) in groups.sorted(by: { ($0.key.season, $0.key.episode) < ($1.key.season, $1.key.episode) }) {
            let ep = se.episode
            // 这一组文件自己的季号（同组内已验证相同）；不同季的集号即使一样也不会进同一组
            let groupSeason = se.season
            // 同一集里可能同时有 1080P 和 4K 两份，按清晰度再分组：每组只留一个，
            // 不同清晰度各自保留（4K 那份不会被当重复删掉）。
            let byQuality = Dictionary(grouping: allInEp) { qualitySuffix($0.name, show: show, season: groupSeason, episode: ep) }
            for (suffixKey, group) in byQuality.sorted(by: { $0.key < $1.key }) {
            _ = suffixKey
            // 同一集有多份时：**体积最大的优先**（用户最新规则：「去重，保存文件最大的一个」）。
            // 体积相同才用中文名/画质做并列裁决。以前是中文名优先、哪怕它小一点，已按用户要求改。
            let sorted = group.sorted(by: preferKeep)
            let keeper = sorted[0]
            // 后缀（4K / HDR / 1080P）保留：4K 和 1080P 是同一集的两份不同清晰度，
            // 前面按集号分组时它们会被并进一组，这里靠后缀区分，避免把 4K 版当重复删掉。
            let suffix = qualitySuffix(keeper.name, show: show, season: groupSeason, episode: ep)
            let target = "\(show) s\(groupSeason)e\(String(format: "%02d", ep))" + suffix
                + ((keeper.name as NSString).pathExtension.isEmpty ? "" : ".\((keeper.name as NSString).pathExtension)")

            // 删除同集其它文件（体积最大优先），删了哪些写进日志，方便核对
            for extra in sorted.dropFirst() {
                do {
                    _ = try await OpenListAPI.remove(extra.url, token: token)
                    removed += 1; removedCount += 1
                    logError("\(show)：第 \(ep) 集重复，删掉「\(extra.name)」(\(extra.size / 1024 / 1024)MB)，" +
                             "保留「\(keeper.name)」(\(keeper.size / 1024 / 1024)MB)")
                } catch { logError("删除重复 \(extra.name) 失败：\(error.localizedDescription)") }
            }
            if keeper.name == target { skippedCount += 1; if skippedNames.count < 30 { skippedNames.append(keeper.name) }; continue }
            do {
                try await OpenListAPI.rename(keeper.url, toName: target, token: token); ok += 1; renamedCount += 1
                details.append("\(keeper.name) → \(target)")
            } catch {
                let msg = error.localizedDescription
                if msg.contains("exists") {
                    do {
                        let occupied = keeper.url.deletingLastPathComponent().appendingPathComponent(target)
                        _ = try await OpenListAPI.remove(occupied, token: token)
                        try await OpenListAPI.rename(keeper.url, toName: target, token: token)
                        ok += 1; renamedCount += 1
                        details.append("\(keeper.name) → \(target)")
                        logError("已删除占位的 \(target) 后完成改名")
                        continue
                    } catch { logError("清占位失败 \(target)：\(error.localizedDescription)") }
                }
                fail += 1
                logError("\(keeper.name) -> \(target) 失败：\(msg)")
            }
        }
        }
        // 没有集号的文件：保持原样，不动它。
        // （以前会从 10000 开始瞎编号，造出 s1e10000 这种垃圾文件名，已废弃）
        if !unknown.isEmpty {
            let names = unknown.map(\.name).prefix(8).joined(separator: "、")
            logError("\(show)：\(unknown.count) 个文件识别不出集号，已跳过不动：\(names)")
        }
        if removed > 0 { logError("\(show)：删除同集多余文件 \(removed) 个") }
        return (ok, fail)
    }

    /// 对根目录 Anime 下的每个子文件夹执行改名：剧名 = 文件夹名
    @MainActor
    static func run(rootPath: String, davBase: URL, username: String, password: String) async -> String {
        var basePath = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if basePath.hasPrefix("/dav") { basePath.removeFirst(4) }
        while basePath.count > 1 && basePath.hasSuffix("/") { basePath.removeLast() }
        guard !basePath.isEmpty else { return "根目录未设置" }

        guard let rootURL = URL(string: davBase.absoluteString + basePath.dropFirst() + "/") else { return "根目录地址无效" }
        var folders: [RemoteEntry] = []
        do {
            folders = try await WebDAV.list(url: rootURL, username: username, password: password).filter { $0.isDirectory }
        } catch { return "读取根目录失败：\(error.localizedDescription)" }

        var ok = 0, fail = 0
        for folder in folders {
            let show = folder.name
            var videos: [RemoteEntry]
            do { videos = try await WebDAV.list(url: folder.url, username: username, password: password)
                .filter { !$0.isDirectory && AppModel.isVideo($0.name) } }
            catch { fail += 1; continue }
            guard !videos.isEmpty else { continue }
            let orderedVideos = videos.sorted { a, b in
                let ka = AppModel.episodeKey(a.name), kb = AppModel.episodeKey(b.name)
                if ka.0 != kb.0 { return ka.0 < kb.0 }
                if ka.1 != kb.1 { return ka.1 < kb.1 }
                return a.name < b.name
            }
            videos = orderedVideos
            let season = max(1, AppModel.season(from: folder.url))
            guard let token = try? await OpenListAPI.login(for: folder.url, username: username, password: password) else { fail += 1; continue }
            for (idx, v) in videos.enumerated() {
                let ep = AppModel.episodeNumber(v.name) ?? (idx + 1)
                let ext = (v.name as NSString).pathExtension
                let newName = "\(show) s\(season)e\(String(format: "%02d", ep))" + (ext.isEmpty ? "" : ".\(ext)")
                if newName == v.name { ok += 1; continue }
                do { try await OpenListAPI.rename(v.url, toName: newName, token: token); ok += 1 }
                catch { fail += 1 }
            }
        }
        return "完成：成功 \(ok) 个，失败 \(fail) 个"
    }
}
