import Foundation

/// 夸克扫码登录。
///
/// 流程（实测自 mediary-scout）：
///   1. CAS 取 token
///   2. 生成二维码内容 `https://su.quark.cn/4_eMHBJ?token=…&client_id=532&v=1.2`
///   3. 轮询 `getServiceTicketByQrcodeToken`，用户扫码确认后拿到 service_ticket
///   4. 用 service_ticket 访问 `pan.quark.cn/account/info?st=…`，
///      跟随重定向收集 drive cookie
///
/// ⚠️ service_ticket 只能兑换一次，重复使用会拿到空 cookie。
enum QuarkQRLogin {
    static let clientId = "532"
    static let casBase = "https://uop.quark.cn/cas/ajax"
    static let accountInfoBase = "https://pan.quark.cn/account/info"
    static let referer = "https://pan.quark.cn/"
    /// 允许的跳转主机：cookie 是 bearer 凭证，绝不能跟到第三方域名。
    static let allowedHosts = ["pan.quark.cn", "quark.cn", "uop.quark.cn"]
    /// CAS 成功码
    static let casOK = 2_000_000

    struct Session {
        let token: String
        /// 二维码里要编码的内容
        let qrContent: String
    }

    enum Status {
        case waiting                // 还没扫
        case confirmed(String)      // 已确认，携带 service_ticket
        case expired
    }

    // MARK: - 1. 取 token

    static func requestToken(session: URLSession) async throws -> Session {
        let rid = UUID().uuidString
        let q =
            "client_id=\(clientId)&v=1.2&request_id=\(rid)&uc_param_str="
        guard let url = URL(string: "\(casBase)/getTokenForQrcodeLogin?\(q)") else {
            throw QuarkQRError.badURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")

        let (data, _) = try await session.data(for: req)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = root["data"] as? [String: Any],
              let members = d["members"] as? [String: Any],
              let token = members["token"] as? String, !token.isEmpty else {
            throw QuarkQRError.noToken
        }
        let content =
            "https://su.quark.cn/4_eMHBJ?token=\(token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token)" +
            "&client_id=\(clientId)&v=1.2&uc_param_str="
        return Session(token: token, qrContent: content)
    }

    // MARK: - 2. 轮询扫码状态

    static func poll(token: String, session: URLSession) async throws -> Status {
        let rid = UUID().uuidString
        let q =
            "client_id=\(clientId)&v=1.2&request_id=\(rid)" +
            "&token=\(token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token)&uc_param_str="
        guard let url = URL(string: "\(casBase)/getServiceTicketByQrcodeToken?\(q)") else {
            throw QuarkQRError.badURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")

        let (data, _) = try await session.data(for: req)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .waiting
        }
        let status = (root["status"] as? NSNumber)?.intValue ?? 0
        let ticket = ((root["data"] as? [String: Any])?["members"] as? [String: Any])?["service_ticket"] as? String ?? ""

        if status == casOK, !ticket.isEmpty { return .confirmed(ticket) }

        // 50004002 = token 不存在/过期；50004001 只是「还没扫」，不能当过期
        let msg = (root["message"] as? String) ?? ""
        if status == 5_000_4002 || msg.range(of: "expire|invalid|过期|失效", options: [.regularExpression, .caseInsensitive]) != nil {
            return .expired
        }
        return .waiting
    }

    // MARK: - 3. 用 ticket 换 cookie

    /// 手动跟随重定向，从 Set-Cookie 里收集夸克网盘的登录凭证。
    static func exchangeCookie(ticket: String, session: URLSession) async throws -> (cookie: String, uid: String) {
        var jar: [String: String] = [:]
        var current: String? = "\(accountInfoBase)?st=\(ticket.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ticket)&fr=pc&platform=pc"

        // 最多跟 6 跳；每跳都必须在允许的主机内
        for _ in 0..<6 {
            guard let urlStr = current, let url = URL(string: urlStr) else { break }
            guard allowedHosts.contains(where: { url.host == $0 || (url.host?.hasSuffix(".\($0)") ?? false) }) else {
                throw QuarkQRError.redirectLeftHost(url.host ?? urlStr)
            }

            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue(defaultUA, forHTTPHeaderField: "User-Agent")
            req.setValue(referer, forHTTPHeaderField: "Referer")
            req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            if !jar.isEmpty {
                req.setValue(jar.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
            }

            let delegate = NoRedirectDelegate()
            let (data, response) = try await session.data(for: req, delegate: delegate)
            _ = data

            // 收集 Set-Cookie
            if let http = response as? HTTPURLResponse,
               let fields = http.allHeaderFields as? [String: Any] {
                for (k, v) in fields where k.lowercased() == "set-cookie" {
                    let lines = (v as? [String]) ?? ["\(v)"]
                    for line in lines { absorb(&jar, raw: line) }
                }
            }

            // 跟随 Location
            if let http = response as? HTTPURLResponse,
               (300..<400).contains(http.statusCode),
               let loc = http.value(forHTTPHeaderField: "Location"),
               let base = URL(string: urlStr) {
                current = URL(string: loc, relativeTo: base)?.absoluteString
            } else {
                current = nil
            }
        }

        // 只保留夸克网盘真正需要的那几个键
        let cookie = Quark.cookieKeys
            .compactMap { k -> String? in
                guard let v = jar[k], !v.isEmpty else { return nil }
                return "\(k)=\(v)"
            }
            .joined(separator: "; ")

        guard !jar["__pus", default: ""].isEmpty else {
            throw QuarkQRError.noCookie
        }
        let uid = QuarkClient.accountUid(from: cookie) ?? ""
        guard !uid.isEmpty else { throw QuarkQRError.noCookie }
        return (cookie, uid)
    }

    // MARK: - 辅助

    /// 吸收一行 Set-Cookie：值非空才写入；带过期标记（epoch/max-age<=0）则删除。
    private static func absorb(_ jar: inout [String: String], raw: String) {
        let parts = raw.split(separator: ";").map(String.init)
        guard let first = parts.first, let eq = first.firstIndex(of: "=") else { return }
        let key = String(first[first.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
        let value = String(first[first.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return }
        if !value.isEmpty {
            jar[key] = value
            return
        }
        // 空值：只在明确是删除时才移除，避免覆盖掉前面拿到的好 cookie
        for attr in parts.dropFirst() {
            let kv = attr.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard kv.count == 2, !kv[1].isEmpty else { continue }
            let name = kv[0].lowercased(), val = kv[1]
            if name == "max-age", let n = Int(val), n <= 0 { jar.removeValue(forKey: key); return }
            if name == "expires" {
                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "en_US_POSIX")
                fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let d = fmt.date(from: val), d <= Date() { jar.removeValue(forKey: key); return }
            }
        }
    }

    private static var defaultUA: String { Quark.userAgent }
}

/// 禁止自动跟随重定向，由调用方逐跳处理并收集 cookie。
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum QuarkQRError: LocalizedError {
    case badURL
    case noToken
    case noCookie
    case redirectLeftHost(String)

    var errorDescription: String? {
        switch self {
        case .badURL: return "登录地址无效"
        case .noToken: return "没拿到登录 token，稍后重试"
        case .noCookie: return "登录未返回有效 Cookie，请重新扫码"
        case .redirectLeftHost(let h): return "登录跳转到了非夸克域名（\(h)），已中止"
        }
    }
}
