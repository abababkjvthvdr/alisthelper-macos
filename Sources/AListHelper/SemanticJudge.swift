import Foundation

/// 转存前/后的「语义判定」——用模型读**真实文件清单**判断每个文件是什么。
///
/// 为什么要有这一层：资源站的分享是**一锅乱炖**，只靠正则永远判不准。
/// 参考 mediary-scout（github.com/fancydirty/mediary-scout）的做法，它的准头来自三点：
///
///   1. **转存后重新读真实落地的文件，逐个分类**，而不是转存前猜：
///      `target episodes / extras (SP/NCOP/subs) / a DIFFERENT work bundled in / duplicates`
///   2. **关键词搜索是通配符**：搜「抓娃娃」出来的可能是综艺、可能是无关动画，
///      必须读过每个标题、只留「真的是这部 + 这个年份」的，绝不把原始列表整个丢给程序
///   3. **合体包里夹带的别的作品永远不映射成集**：
///      他们的原话是「El Camino inside a Breaking Bad pack」——
///      绝命毒师合集里塞了《续命之徒》电影。我们踩的坑一模一样：
///      搜「仙逆」的合集里夹着《剧场版：弑仙之战》《一斩苍穹》《成也萧河》。
///
/// 我们以前的做法是转存前按文件名正则筛一遍就信了，所以「外面标题写着仙逆、
/// 里面装别的剧」这种情况全漏。这一层就是补上语义判断。
///
/// 没配模型时**自动降级**：返回 nil，调用方走原来的规则，功能不崩。
enum SemanticJudge {

    /// 一个待判定的文件。
    struct FileItem {
        var name: String
        var sizeMB: Int
        var isVideo: Bool
    }

    /// 模型对单个文件的判定。
    enum Kind: String {
        case target     // 本剧/本片的正片
        case extra      // 花絮、预告、NCOP、字幕、封面
        case otherWork  // 夹带的别的作品（合集里混进来的）
        case duplicate  // 同一集的重复版本
        case unclear    // 判不了
    }

    struct Verdict {
        var name: String
        var kind: Kind
        var episode: Int?
        var reason: String
    }

    /// 模型配置：OpenAI 兼容接口（DeepSeek / OpenAI / 智谱 / ollama 都行）。
    struct Config {
        var baseURL: String
        var model: String
        var apiKey: String
        var enabled: Bool

        private(set) static var lastModelsFailure: String? = nil
        static func modelsFailure(baseURL: String, apiKey: String) -> String? {
            lastModelsFailure
        }

        static let userDefaultsKey = "rc.llm.judge"

        private static func normalizeAPIKey(_ raw: String) -> String {
            // A pasted credential sometimes includes repeated lines or surrounding whitespace.
            // Use the first unique non-empty line, so header values remain valid.
            var seen = Set<String>()
            return raw.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty && seen.insert($0).inserted }) ?? ""
        }

        private static func modelListURL(baseURL: String, apiKey: String) -> URL? {
            var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            while base.hasSuffix("/") { base.removeLast() }
            var raw: String
            if base.hasSuffix("/models") { raw = base }
            else if base.hasSuffix("/v1") { raw = base + "/models" }
            else { raw = base + "/v1/models" }
            // Some lightweight gateways expose a public /models route but require
            // API-key authorization. Try standard Bearer first; callers may use query fallback.
            guard let url = URL(string: raw) else { return nil }
            return url
        }

        /// 从接口自动查询模型列表。用户填完接口和密钥后不必手动猜模型名。
        static func fetchModels(baseURL: String, apiKey: String, timeout: TimeInterval = 20) async -> [String]? {
            lastModelsFailure = nil
            var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            while base.hasSuffix("/") { base.removeLast() }
            let urlString: String
            if base.hasSuffix("/models") { urlString = base }
            else if base.hasSuffix("/v1") { urlString = base + "/models" }
            else { urlString = base + "/v1/models" }
            guard let url = URL(string: urlString) else {
                lastModelsFailure = "接口地址格式不正确。"
                return nil
            }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = timeout
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let key = normalizeAPIKey(apiKey)
            if !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = timeout
            configuration.waitsForConnectivity = false
            configuration.connectionProxyDictionary = SystemProxy.sessionDictionary()
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            for attempt in 0..<3 {
                do {
                    let (data, response) = try await session.data(for: request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard code == 200 else {
                        let body = String(data: data, encoding: .utf8)?.prefix(180) ?? ""
                        if code == 401 || code == 403 {
                            lastModelsFailure = "API 密钥鉴权失败 (HTTP \(code))。请更新密钥后重试。"
                        } else {
                            lastModelsFailure = "API 返回 HTTP \(code)：\(body)"
                        }
                        if (400..<500).contains(code), code != 429 { return nil }
                        if attempt < 2 { try? await Task.sleep(nanoseconds: 800_000_000) }
                        continue
                    }
                    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let rows = root["data"] as? [[String: Any]] else {
                        lastModelsFailure = "接口已响应，但 JSON 中没有 data 模型列表。"
                        return nil
                    }
                    let models = rows.compactMap { $0["id"] as? String }
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    guard !models.isEmpty else {
                        lastModelsFailure = "接口返回了空模型列表。"
                        return nil
                    }
                    lastModelsFailure = nil
                    return Array(Set(models)).sorted()
                } catch {
                    lastModelsFailure = "网络/TLS 错误：\(error.localizedDescription)"
                    if attempt < 2 { try? await Task.sleep(nanoseconds: 800_000_000) }
                }
            }
            return nil
        }

        /// 从设置里读一份。没配全就当没开。
        static func load() -> Config? {
            let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
            guard let raw = d.dictionary(forKey: userDefaultsKey) else { return nil }
            let enabled = (raw["enabled"] as? Bool) ?? false
            let base = (raw["baseURL"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let model = (raw["model"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = Self.normalizeAPIKey(raw["apiKey"] as? String ?? "")
            guard enabled, !base.isEmpty, !model.isEmpty else { return nil }
            return Config(baseURL: base, model: model, apiKey: key, enabled: true)
        }

        static func save(_ c: Config) {
            let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
            d.set(["enabled": c.enabled, "baseURL": c.baseURL, "model": c.model,
                   "apiKey": normalizeAPIKey(c.apiKey)], forKey: userDefaultsKey)
        }
    }

    /// 服务连续失败后暂停一段时间，避免每次转存都白等。
    ///
    /// 实测那个中转（aizfz.xyz）会长时间 TLS 断连，如果每次都老实重试 4 次 × 45 秒，
    /// 用户每存一部剧都要多等 3 分钟，比没有这个功能还糟。
    /// 所以：**连续失败 2 次就冷却 10 分钟**，冷却期间直接跳过（返回 nil，走原规则）。
    /// 最近一次 chat 失败的具体原因（给设置页的「测试」显示）
    private(set) static var lastChatFailure: String? = nil

    private static var consecutiveFailures = 0
    private static var cooldownUntil: Date? = nil

    static var isCoolingDown: Bool {
        if let t = cooldownUntil, Date() < t { return true }
        return false
    }

    private static func noteFailure() {
        consecutiveFailures += 1
        if consecutiveFailures >= 2 {
            cooldownUntil = Date().addingTimeInterval(600)
            DistLog.write("semantic-judge: 连续失败，冷却 10 分钟")
        }
    }

    private static func noteSuccess() {
        consecutiveFailures = 0
        cooldownUntil = nil
    }

    /// 转存前判定分享里的视频，返回每个名字对应的 AI 结论。
    ///
    /// 模型不是“建议器”：当用户启用 AI 后，调用方只会保留 AI 明确认定为 `target` 的视频。
    /// 这和本地规则共同构成两道门，避免“外面标题正确、里面却混了别的剧”的情况。
    static func classify(showName: String,
                         year: String,
                         kind: String,
                         outerTitle: String,
                         files: [FileItem],
                         timeout: TimeInterval = 30,
                         bypassCooldown: Bool = false) async -> [Verdict]? {
        // 冷却只用于自动转存时省时间；**用户手动点「测试」必须真的发请求**，
        // 否则密钥换了、服务恢复了，界面还一直显示「接口不可用」——
        // 用户实测就是这样：key 完全正常（curl 200），测试却一直失败。
        guard bypassCooldown || !isCoolingDown else {
            lastChatFailure = "AI 判定处于冷却中（之前连续失败过）。点「测试」会忽略冷却直接请求。"
            return nil
        }
        guard let cfg = Config.load() else { return nil }
        guard !files.isEmpty else { return [] }

        // 文件太多时按批次判定；每个文件都必须获得结论，不能只看前 120 个。
        // 分享里常有数百集，截断会让后面的未知文件绕过 AI 过滤。
        var all: [Verdict] = []
        for batch in files.chunked(into: 80) {
            guard let content = await classifyBatch(cfg: cfg,
                                                    showName: showName,
                                                    year: year,
                                                    kind: kind,
                                                    outerTitle: outerTitle,
                                                    files: batch,
                                                    timeout: timeout),
                  let verdicts = parse(content) else {
                noteFailure()
                return nil
            }
            all.append(contentsOf: verdicts)
        }
        noteSuccess()
        return all
    }

    private static func classifyBatch(cfg: Config,
                                      showName: String,
                                      year: String,
                                      kind: String,
                                      outerTitle: String,
                                      files: [FileItem],
                                      timeout: TimeInterval) async -> String? {
        let listed = files.enumerated().map { i, f in
            "\(i + 1). \(f.name)  [\(f.sizeMB)MB\(f.isVideo ? " 视频" : "")]"
        }.joined(separator: "\n")

        let system = """
        你是影视资源整理助手。你的唯一任务：判断分享里每个文件属于哪一类。
        你只输出 JSON，不输出任何解释文字。

        判定类别（kind 只能取这五个值之一）：
        - "target"    ：这就是目标剧/电影的正片内容（某一集，或整部电影）
        - "extra"     ：花絮、预告、NCOP/NCED、字幕文件、封面图、说明文件、种子等
        - "otherWork" ：别的作品、同名不同年、衍生剧、真人短剧、合集夹带内容
        - "duplicate" ：和另一个文件是同一集的重复版本
        - "unclear"   ：无法从名称和结构确认

        硬规则：
        1. 同名不同年一定是 otherWork。
        2. 同名 IP 的剧场版/特别篇/衍生作品一定是 otherWork，除非目标本身就是它。
        3. 一整套短剧/微短剧不是电影；几十个 6~30MB 小段是 otherWork。
        4. 文件名可能被伪装；要综合外层标题、目标年份、集号范围和整批文件结构。
        5. 纯数字文件名没有独立证据。只有外层标题明确目标、整个批次集号没有超界且命名结构一致时，才可判 target；拿不准必须判 unclear。
        6. 不要把含有目标两字、但明显是另一部更长标题的作品当 target，例如《修仙逆袭记》不是《仙逆》。
        """

        let user = """
        目标作品：《\(showName)》  年份：\(year.isEmpty ? "未知" : year)  类型：\(kind == "movie" ? "电影" : "剧集")
        资源站外层标题：「\(outerTitle)」

        分享里的真实文件（本批 \(files.count) 个）：
        \(listed)

        必须覆盖上面列出的每一个文件。输出 JSON：
        {"files":[{"name":"原文件名","kind":"target|extra|otherWork|duplicate|unclear","episode":集号或null,"reason":"一句话理由"}]}
        """
        return await chat(cfg: cfg, system: system, user: user, timeout: timeout)
    }

    /// 最小可用的 OpenAI 兼容 chat 调用。
    ///
    /// 实测踩到的问题（第三方中转 aizfz.xyz）：
    ///   - **必须带 `Accept: application/json`**，不带会 TLS 层直接被断开（EOF）
    ///   - 服务本身间歇性抽风，同一个请求时好时坏，所以要**自动重试**
    ///   - curl 用的 LibreSSL 握手会失败，但 URLSession（系统安全框架）能通，
    ///     所以这里不用 curl、照常用 URLSession
    private static func chat(cfg: Config, system: String, user: String, timeout: TimeInterval) async -> String? {
        var base = cfg.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        // 用户可能填 `https://aizfz.xyz/v1`、`https://aizfz.xyz`，都兼容
        let urlStr: String
        if base.hasSuffix("/chat/completions") { urlStr = base }
        else if base.hasSuffix("/v1") { urlStr = base + "/chat/completions" }
        else { urlStr = base + "/v1/chat/completions" }
        guard let url = URL(string: urlStr) else { return nil }

        let body: [String: Any] = [
            "model": cfg.model,
            "temperature": 0,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }

        // 最多试 2 次：服务真挂的时候重试再多次也没用，反而让用户白等
        for attempt in 0..<2 {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = timeout
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            // 关键：不带这个头，服务会在 TLS 层直接断（实测）
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if !cfg.apiKey.isEmpty {
                req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization")
            }
            req.httpBody = payload

            if let (respData, resp) = try? await URLSession.shared.data(for: req) {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200,
                   let root = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] {
                    // 标准 OpenAI 格式：choices[0].message.content
                    if let choices = root["choices"] as? [[String: Any]],
                       let msg = choices.first?["message"] as? [String: Any],
                       let content = msg["content"] as? String {
                        lastChatFailure = nil
                        return content
                    }
                    // 部分 DeepSeek 第三方中转直接回 {content:"..."} 或 {data:{content:"..."}}
                    if let content = root["content"] as? String { return content }
                    if let data = root["data"] as? [String: Any], let content = data["content"] as? String { return content }
                }
                let preview = String(data: respData, encoding: .utf8)?.prefix(160) ?? ""
                DistLog.write("semantic-judge: 第\(attempt + 1)次 HTTP \(code) \(preview)")
                // 4xx（除了 429 限流）重试也没用，直接放弃；把具体原因记下来给界面显示
                if (400..<500).contains(code), code != 429 {
                    lastChatFailure = (code == 401 || code == 403)
                        ? "密钥无效（HTTP \(code)）。请重新复制 API Key，注意区分数字 0 和字母 O。"
                        : "服务返回 HTTP \(code)：\(preview)"
                    return nil
                }
            } else {
                DistLog.write("semantic-judge: 第\(attempt + 1)次 连接失败")
            }
            if attempt < 1 { try? await Task.sleep(nanoseconds: 1_200_000_000) }
        }
        return nil
    }

    /// 从模型回复里抠 JSON（它有时会包 ```json 代码块）。
    private static func parse(_ text: String) -> [Verdict]? {
        var s = text
        if let r = s.range(of: "```json") { s = String(s[r.upperBound...]) }
        if let r = s.range(of: "```") { s = String(s[..<r.lowerBound]) }
        guard let start = s.firstIndex(of: "{"), let end = s.lastIndex(of: "}") else { return nil }
        s = String(s[start...end])
        guard let d = s.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let arr = root["files"] as? [[String: Any]] else { return nil }
        return arr.compactMap { item in
            guard let name = item["name"] as? String,
                  let rawKind = item["kind"] as? String,
                  let kind = Kind(rawValue: rawKind) else { return nil }
            let episode: Int?
            if let n = item["episode"] as? NSNumber { episode = n.intValue }
            else if let s = item["episode"] as? String { episode = Int(s) }
            else { episode = nil }
            return Verdict(name: name, kind: kind, episode: episode,
                           reason: (item["reason"] as? String) ?? "")
        }
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map { start in
            Array(self[start..<Swift.min(start + size, count)])
        }
    }
}
