import Foundation

/// 夸克网盘 PC 网页端客户端。
///
/// 协议来自 mediary-scout 的实测结论：
/// - 网页端接口在 `drive-pc.quark.cn`，固定 `pr=ucpro&fr=pc&uc_param_str=` 查询串
/// - 响应统一 `{code, message, data}`，`code == 0` 为成功
/// - cookie 失效时返回 HTTP 401 + `code == 31001`（require login）
/// - 转存是四步链：换 stoken → 列分享详情 → 保存 → 轮询任务
/// - 磁力/离线在网页端没有可用接口，只能走分享链
///
/// 所有请求都靠 cookie 鉴权，不需要 kps/sign/vcode 之类的签名参数。
enum Quark {
    /// 默认 UA：与网页端一致，避免被判成异常客户端。
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/124 Safari/537.36"
    static let referer = "https://pan.quark.cn/"
    static let origin = "https://pan.quark.cn"
    static let baseURL = "https://drive-pc.quark.cn"
    static let query = "pr=ucpro&fr=pc&uc_param_str="

    /// 需要从登录回调里收集的 cookie 键。
    static let cookieKeys = [
        "__pus", "__uid", "__kps", "__ktd", "__puus", "_UP_A4A_11_", "_UP_D_",
    ]
}

/// 夸克 cookie 已失效（在别处登录/过期）。与普通失败区分开，
/// 以便上层冻结该网盘而不是反复重试。
struct QuarkAuthError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 一次目录/分享条目。
struct QuarkItem {
    var fid: String = ""
    var name: String = ""
    var isDir: Bool = false
    var size: Int64 = 0
    /// 仅在分享详情里出现，保存时需要带上。
    var shareFidToken: String = ""
    /// 它在分享里的父目录（"0" = 分享根）。判断「是不是分享根上的那个壳目录」要用。
    var pdirFid: String = ""
    /// 分享里的上传时间（秒）。同一批上传的文件时间一样，
    /// 用它可以认出「后来插进来、名字里又没写集号」的外来文件（`2.mp4` 这种）。
    var createdAt: Double = 0
}

/// 夸克网页端 HTTP 客户端。
final class QuarkClient {
    private let cookie: String
    private let session: URLSession

    init(cookie: String) {
        // 粘贴来的 cookie 常见外层引号，去掉
        var c = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.hasPrefix("\""), c.hasSuffix("\""), c.count > 2 {
            c = String(c.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        self.cookie = c

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - 底层请求

    private func headers() -> [String: String] {
        [
            "Cookie": cookie,
            "User-Agent": Quark.userAgent,
            "Referer": Quark.referer,
            "Origin": Quark.origin,
            "Content-Type": "application/json",
            "Accept": "application/json, text/plain, */*",
        ]
    }

    /// GET + 查询参数；返回 `data` 字段。
    private func getData(_ path: String, _ params: [(String, String)]) async throws -> Any? {
        var comps = URLComponents(string: Quark.baseURL + path)!
        var items = URLComponents(string: "?" + Quark.query)!.queryItems ?? []
        for (k, v) in params { items.append(URLQueryItem(name: k, value: v)) }
        comps.queryItems = items
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "GET"
        for (k, v) in headers() { req.setValue(v, forHTTPHeaderField: k) }
        return try await send(req, genericPrefix: path)
    }

    /// GET，path 里已经带好完整 query（需要自己控制编码顺序时用）。
    private func getRaw(_ pathWithQuery: String) async throws -> Any? {
        guard let url = URL(string: Quark.baseURL + pathWithQuery) else { throw QuarkError.badURL(pathWithQuery) }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in headers() { req.setValue(v, forHTTPHeaderField: k) }
        return try await send(req, genericPrefix: "/1/clouddrive/share/sharepage/detail")
    }

    /// POST JSON；返回 `data` 字段。
    private func postData(_ path: String, _ body: [String: Any]) async throws -> Any? {
        guard let url = URL(string: Quark.baseURL + path + "?" + Quark.query) else {
            throw QuarkError.badURL(path)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in headers() { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(req, genericPrefix: path)
    }

    /// 解析 `{code, message, data}`：成功返回 data，鉴权失败抛 QuarkAuthError，其余抛普通错误。
    private func send(_ req: URLRequest, genericPrefix: String) async throws -> Any? {
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuarkError.http(status, genericPrefix)
        }
        let code = (obj["code"] as? NSNumber)?.intValue ?? -1
        let message = (obj["message"] as? String) ?? (obj["msg"] as? String) ?? ""
        if code == 0 { return obj["data"] }

        // 31001 / 语义化登录失效 → 专门的鉴权错误
        if code == 31001 || message.range(of: "require login|未登录|登录|登陆|relogin",
                                          options: [.regularExpression, .caseInsensitive]) != nil {
            throw QuarkAuthError(message: "夸克 Cookie 已失效：\(message)")
        }
        // 32003/32004/41035/41014 是容量/会员权益/转存额度限制，和登录无关。
        // 真实案例：code=32003, message="capacity limit[{0}]"，随后任务查询报 invalid/unknown task。
        // 根因是保存任务因超限根本没建成功，不是 task_id 错了，也不是 Cookie 错了。
        if code == 32003 || code == 32004 || code == 41035 || code == 41014 {
            throw QuarkError.quotaLimit(message.isEmpty ? "code=\(code)" : message)
        }
        throw QuarkError.api(code, message, genericPrefix)
    }

    // MARK: - 读取

    /// 目录内容。
    func listItems(directoryId: String, page: Int = 1, size: Int = 50) async throws -> [QuarkItem] {
        let data = try await getData("/1/clouddrive/file/sort", [
            ("pdir_fid", directoryId),
            ("_page", String(page)),
            ("_size", String(size)),
            ("_fetch_total", "1"),
            ("_sort", "file_type:asc,updated_at:desc"),
        ])
        return Self.items(from: data)
    }

    /// 单个文件/目录的身份，含父目录 fid。
    func fileInfo(fid: String) async throws -> QuarkItem {
        let data = try await getData("/1/clouddrive/file/info", [("fid", fid)])
        guard let rec = data as? [String: Any] else { return QuarkItem() }
        return QuarkItem(
            fid: Self.str(rec["fid"]),
            name: Self.str(rec["file_name"]),
            isDir: (rec["dir"] as? Bool) ?? false,
            size: Self.int64(rec["size"])
        )
    }

    /// 容量信息（会员接口）。
    func space() async throws -> (total: Int64, used: Int64)? {
        let data = try await getData("/1/clouddrive/member", [])
        guard let rec = data as? [String: Any] else { return nil }
        let total = Self.int64(rec["total_capacity"])
        let used = Self.int64(rec["use_capacity"])
        guard total > 0 else { return nil }
        return (total, used)
    }

    // MARK: - 写入

    /// 新建目录，返回 fid。
    func createFolder(name: String, parentId: String) async throws -> String {
        let data = try await postData("/1/clouddrive/file", [
            "pdir_fid": parentId,
            "file_name": name,
            "dir_path": "",
            "dir_init_lock": false,
        ])
        let fid = Self.str((data as? [String: Any])?["fid"])
        guard !fid.isEmpty else { throw QuarkError.missingFid }
        return fid
    }

    /// 找同名目录，没有就建。夸克允许重名，同部剧的多个季必须落进同一个目录。
    /// 备注：夸克一页 50 条，parentId 下目录多了要翻页，不然会看漏、又建一个重名目录。
    func findOrCreateFolder(name: String, parentId: String) async throws -> String {
        let existing = try await listAllItems(directoryId: parentId)
        if let hit = existing.first(where: { $0.isDir && $0.name == name }), !hit.fid.isEmpty {
            return hit.fid
        }
        return try await createFolder(name: name, parentId: parentId)
    }

    /// 把一个目录下的全部条目翻完（夸克默认一页 50 条，最多取 10 页）。
    func listAllItems(directoryId: String, pageSize: Int = 100) async throws -> [QuarkItem] {
        var out: [QuarkItem] = []
        for page in 1...10 {
            let items = try await listItems(directoryId: directoryId, page: page, size: pageSize)
            out += items
            if items.count < pageSize { break }
        }
        return out
    }

    func rename(fid: String, to name: String) async throws {
        _ = try await postData("/1/clouddrive/file/rename", [
            "fid": fid,
            "file_name": name,
        ])
    }

    func move(fids: [String], to directoryId: String) async throws {
        guard !fids.isEmpty else { return }
        let data = try await postData("/1/clouddrive/file/move", [
            "filelist": fids,
            "to_pdir_fid": directoryId,
            "exclude_fids": [],
            "action_type": 1,
        ])
        let taskId = Self.str((data as? [String: Any])?["task_id"])
        if !taskId.isEmpty {
            _ = try await pollTask(taskId)
        }
    }

    func delete(fids: [String]) async throws {
        guard !fids.isEmpty else { return }
        let data = try await postData("/1/clouddrive/file/delete", [
            "action_type": 2,          // 2 = 移入回收站
            "filelist": fids,
            "exclude_fids": [],
        ])
        let taskId = Self.str((data as? [String: Any])?["task_id"])
        if !taskId.isEmpty {
            _ = try await pollTask(taskId)
        }
    }

    // MARK: - 转存四步链

    /// 第 1 步：分享链 → stoken。
    func shareToken(pwdId: String, passcode: String) async throws -> String {
        let data = try await postData("/1/clouddrive/share/sharepage/token", [
            "pwd_id": pwdId,
            "passcode": passcode,
        ])
        let stoken = Self.str((data as? [String: Any])?["stoken"])
        guard !stoken.isEmpty else { throw QuarkError.missingStoken }
        return stoken
    }

    /// 第 2 步：列出分享内容（每项带 share_fid_token）。
    ///
    /// 注意：以前这里漏了 `pwd_id`/`stoken`/`pdir_fid` 之外的参数，
    /// 更重要的是没带 share detail 必须要的 `_fetch_total`/`_size` 分页——
    /// 一次只拿 50 项，大分享（几百集的国漫）会漏掉后面的集。
    /// 这里改成按页取到底，最多 maxPages 页。
    func shareDetail(pwdId: String, stoken: String, pdirFid: String = "0", maxPages: Int = 12) async throws -> [QuarkItem] {
        var out: [QuarkItem] = []
        for page in 1...maxPages {
            // 参数跟网页版一字不差：stoken 必须先做 URL 编码再拼 query，
            // 带 `+` `/` `=` 的 stoken 不编码会被服务端当成别的字符，
            // 于是报 `14001 Bad Parameter: [非法token]`（Cookie 其实是好的）。
            // 另外 pr 必须是 `ucpro`、fr 必须是 `pc`，这里单独拼，不走公共 query。
            let esc = { (v: String) in
                v.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
                    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? v
            }
            let query = [
                ("pr", "ucpro"), ("fr", "pc"),
                ("pwd_id", pwdId), ("stoken", stoken), ("pdir_fid", pdirFid),
                ("force", "0"), ("_page", String(page)), ("_size", "50"),
                ("_fetch_banner", "0"), ("_fetch_share", "0"), ("_fetch_total", "1"),
                ("_sort", "file_type:asc,updated_at:desc"),
            ].map { "\($0.0)=\(esc($0.1))" }.joined(separator: "&")
            let data = try await getRaw("/1/clouddrive/share/sharepage/detail?" + query)
            let batch = Self.items(from: data)
            out += batch
            let total = Self.int64((data as? [String: Any])?["total"])
            if batch.count < 50 { break }
            if total > 0, Int64(out.count) >= total { break }
        }
        return out
    }

    /// 分享里的文件清单（递归展开子目录）。
    /// 用来判断：这个分享到底有多少集、有没有夹带别的剧。
    func shareTree(pwdId: String, stoken: String, maxDepth: Int = 3) async throws -> [QuarkItem] {
        let root = try await shareDetail(pwdId: pwdId, stoken: stoken)
        if root.count == 1, let only = root.first, only.isDir,
           let inner = try? await shareDetail(pwdId: pwdId, stoken: stoken, pdirFid: only.fid),
           !inner.isEmpty {
            // 大多数分享是「剧名/」包一层，直接看里面
            return try await flatten(inner, pwdId: pwdId, stoken: stoken, depth: 1, maxDepth: maxDepth)
        }
        return try await flatten(root, pwdId: pwdId, stoken: stoken, depth: 0, maxDepth: maxDepth)
    }

    /// 和 shareTree 一样拆壳，但**记住每个文件来自哪一层文件夹**，用来判断它是第几季。
    /// 分享里常见的结构是 `…/第一季/1.mp4`、`…/第二季/1.mkv`：
    /// 只把文件拍平，两个「1」就分不清季了（用户实测第二季第 1 集被当成第一季的重复被丢掉）。
    func shareTreeTagged(pwdId: String, stoken: String, maxDepth: Int = 4) async throws -> [(item: QuarkItem, season: Int?)] {
        let root = try await shareDetail(pwdId: pwdId, stoken: stoken)
        if root.count == 1, let only = root.first, only.isDir,
           let inner = try? await shareDetail(pwdId: pwdId, stoken: stoken, pdirFid: only.fid),
           !inner.isEmpty {
            return try await flattenTagged(inner, pwdId: pwdId, stoken: stoken,
                                           depth: 1, maxDepth: maxDepth,
                                           season: ManualOrganize.folderSeason(only.name))
        }
        return try await flattenTagged(root, pwdId: pwdId, stoken: stoken,
                                       depth: 0, maxDepth: maxDepth, season: nil)
    }

    private func flattenTagged(_ items: [QuarkItem], pwdId: String, stoken: String,
                               depth: Int, maxDepth: Int, season: Int?) async throws -> [(item: QuarkItem, season: Int?)] {
        guard depth < maxDepth else { return items.map { ($0, season) } }
        var out: [(item: QuarkItem, season: Int?)] = []
        for item in items {
            if item.isDir {
                if let kids = try? await shareDetail(pwdId: pwdId, stoken: stoken, pdirFid: item.fid) {
                    let inner = ManualOrganize.folderSeason(item.name) ?? season
                    out += try await flattenTagged(kids, pwdId: pwdId, stoken: stoken,
                                                   depth: depth + 1, maxDepth: maxDepth, season: inner)
                }
            } else {
                out.append((item, season))
            }
        }
        return out
    }

    private func flatten(_ items: [QuarkItem], pwdId: String, stoken: String,
                         depth: Int, maxDepth: Int) async throws -> [QuarkItem] {
        guard depth < maxDepth else { return items }
        var out: [QuarkItem] = []
        for item in items {
            if item.isDir {
                if let kids = try? await shareDetail(pwdId: pwdId, stoken: stoken, pdirFid: item.fid) {
                    out += try await flatten(kids, pwdId: pwdId, stoken: stoken, depth: depth + 1, maxDepth: maxDepth)
                }
            } else {
                out.append(item)
            }
        }
        return out
    }

    /// 第 3 步：保存到目标目录，返回 task_id。
    func saveShare(pwdId: String, stoken: String, items: [QuarkItem], to directoryId: String) async throws -> String {
        let fids = items.map(\.fid).filter { !$0.isEmpty }
        let tokens = items.map(\.shareFidToken).filter { !$0.isEmpty }
        guard !fids.isEmpty else { throw QuarkError.shareEmpty }
        let data = try await postData("/1/clouddrive/share/sharepage/save", [
            "fid_list": fids,
            "fid_token_list": tokens,
            "to_pdir_fid": directoryId,
            "pwd_id": pwdId,
            "stoken": stoken,
            "pdir_fid": "0",
            "scene": "link",
        ])
        let taskId = Self.str((data as? [String: Any])?["task_id"])
        guard !taskId.isEmpty else { throw QuarkError.missingTaskId }
        return taskId
    }

    /// 第 4 步：轮询任务直到 status == 2（完成）。
    @discardableResult
    func pollTask(_ taskId: String, attempts: Int = 12, delayMs: UInt64 = 800) async throws -> Bool {
        for i in 0..<attempts {
            let data = try await getData("/1/clouddrive/task", [
                ("task_id", taskId),
                ("retry_index", String(i)),
            ])
            let status = Self.int64((data as? [String: Any])?["status"])
            if status == 2 { return true }
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
        }
        return false
    }

    // MARK: - 分享链接解析

    /// `https://pan.quark.cn/s/<pwd_id>[?passcode=xxx]` → (pwd_id, passcode)
    /// 锚定在主机边界，避免 `evilpan.quark.cn` 这类仿冒域名被误判。
    static func parseShareURL(_ raw: String) -> (pwdId: String, passcode: String)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let re = try? NSRegularExpression(
            pattern: #"^\s*(?:https?:\/\/)?pan\.quark\.cn\/s\/([0-9a-zA-Z]+)(?:[?#]([^#]*))?"#
        ) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, range: range) else { return nil }
        guard let idRange = Range(m.range(at: 1), in: text) else { return nil }
        let pwdId = String(text[idRange])
        var passcode = ""
        if m.numberOfRanges > 2, let qRange = Range(m.range(at: 2), in: text) {
            let q = String(text[qRange])
            let comps = URLComponents(string: "?" + q)
            passcode = comps?.queryItems?.first(where: {
                $0.name == "passcode" || $0.name == "pwd"
            })?.value ?? ""
        }
        return (pwdId, passcode)
    }

    /// 从 cookie 里提取稳定的账号标识（`__uid` 优先，退 `__kps`）。
    static func accountUid(from cookie: String) -> String? {
        for key in ["__uid", "__kps"] {
            if let re = try? NSRegularExpression(pattern: "(?:^|;|\\s)\(NSRegularExpression.escapedPattern(for: key))=([^;]+)"),
               let m = re.firstMatch(in: cookie, range: NSRange(cookie.startIndex..., in: cookie)),
               let r = Range(m.range(at: 1), in: cookie) {
                return String(cookie[r]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: - 解析辅助

    private static func items(from data: Any?) -> [QuarkItem] {
        guard let rec = data as? [String: Any], let list = rec["list"] as? [[String: Any]] else { return [] }
        return list.map {
            QuarkItem(
                fid: str($0["fid"]),
                name: str($0["file_name"]),
                isDir: ($0["dir"] as? Bool) ?? false,
                size: int64($0["size"]),
                shareFidToken: str($0["share_fid_token"]),
                pdirFid: str($0["pdir_fid"]),
                createdAt: Self.dbl($0["created_at"]) > 0 ? Self.dbl($0["created_at"]) : Self.dbl($0["updated_at"])
            )
        }
    }

    static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    static func dbl(_ v: Any?) -> Double {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) ?? 0 }
        return 0
    }

    static func int64(_ v: Any?) -> Int64 {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) ?? 0 }
        return 0
    }
}

enum QuarkError: LocalizedError {
    case badURL(String)
    case http(Int, String)
    case api(Int, String, String)
    /// 32003/32004/41035/41014：容量、会员权益或转存额度超限。
    /// 这类错误**不是 Cookie 失效**，重试和换链接都没有用。
    case quotaLimit(String)
    case missingFid
    case missingStoken
    case missingTaskId
    case shareEmpty

    var errorDescription: String? {
        switch self {
        case .badURL(let p): return "地址无效：\(p)"
        case .http(let s, let p): return "夸克接口返回异常（HTTP \(s)）：\(p)"
        case .api(let c, let m, let p): return "夸克接口失败（code=\(c)）：\(m) [\(p)]"
        case .quotaLimit(let m):
            return "夸克容量/权益超限（不是 Cookie 失效）：\(m)。清空间、恢复会员或等额度重置后再转存"
        case .missingFid: return "夸克没有返回目录 ID"
        case .missingStoken: return "夸克没有返回分享 stoken（分享可能已失效）"
        case .missingTaskId: return "夸克没有返回任务 ID"
        case .shareEmpty: return "分享里没有可转存的文件"
        }
    }
}
