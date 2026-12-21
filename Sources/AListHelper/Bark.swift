import Foundation

/// Bark 推送。复用「Infuse 改名」里已经保存的 Bark Key，不另存一份。
enum Bark {
    /// 测试推送的结果
    enum TestResult { case ok, queued, badKey }

    /// 只推一条到指定 Key，并把服务器返回码带回来。
    static func sendTest(to key: String) -> TestResult {
        let raw = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return .badKey }
        let base: String
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            base = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        } else {
            base = "https://api.day.app/\(raw)"
        }
        // 和正式推送走同一个接口（POST JSON），测试通过 = 正式推送的链路是通的
        guard let url = URL(string: base) else { return .badKey }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "title": "AList Helper 测试推送",
            "body": "能看到这条，追更/巡检推送就没问题。",
            "group": "资源中心",
        ])
        let sem = DispatchSemaphore(value: 0)
        var code = -1
        var text = ""
        URLSession(configuration: .default).dataTask(with: req) { data, resp, _ in
            code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 16)
        DistLog.write("bark-test-result \(code) \(text.prefix(160))")
        if code == 200 { return .ok }
        if code == -1 { return .queued }
        return .badKey
    }

    /// 向所有已配置的 Key 推送一条通知。
    /// 点「测试推送」：把服务端返回的原文写进日志，配置错（key 不对 / 服务不可达）能一眼看出来
    static func test(title: String = "AListHelper 测试", body: String = "如果你收到这条，说明 Bark 配置正常") {
        DistLog.write("bark-test start keys=\(TimedRename.loadBarkKeys().count)")
        push(title: title, body: body)
    }

    static func push(title: String, body: String, group: String = "资源中心") {
        let keys = TimedRename.loadBarkKeys().map(\.key).filter { !$0.isEmpty }
        guard !keys.isEmpty else {
            DistLog.write("bark-skip 没配置 key：\(title)")
            return
        }
        // 内容为空的推送发出去就是用户看到的那个「empty message」——
        // 标题或正文空白时干脆不发，并且把原因写进日志，免得以为推送成功了。
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !b.isEmpty else {
            DistLog.write("bark-skip 内容为空：title=\(t) body=\(b)")
            return
        }
        DistLog.write("bark-push \(t) | \(b.replacingOccurrences(of: "\n", with: " / "))")

        for key in keys {
            // Key 可能是完整地址，也可能只是 token
            let base: String
            if key.hasPrefix("http://") || key.hasPrefix("https://") {
                base = key.hasSuffix("/") ? String(key.dropLast()) : key
            } else {
                base = "https://api.day.app/\(key)"
            }
            guard var comps = URLComponents(string: base) else { continue }
            var items = comps.queryItems ?? []
            items.append(URLQueryItem(name: "group", value: group))
            comps.queryItems = items

            // 用 POST JSON，而不是把正文拼进 URL 路径：
            // 巡检正文是多行（换行、`·`、`—`），拼进路径会被截断/拒绝，
            // Bark 服务端拿到空 content → 手机上就是「empty message」。
            var req = URLRequest(url: comps.url ?? URL(string: base)!)
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let payload: [String: String] = ["title": t, "body": b, "group": group]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload, options: [])
            URLSession(configuration: .default).dataTask(with: req) { data, resp, err in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                DistLog.write("bark-result \(code) \(text.prefix(120)) \(err?.localizedDescription ?? "")")
            }.resume()
        }
    }
}
