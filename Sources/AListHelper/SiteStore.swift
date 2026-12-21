import Foundation

/// 资源站配置：内置两家 + 用户自己加的。
///
/// 用户添加的站点只要填「搜索接口模板」，用 `{kw}` 占位关键词，例如：
///   https://example.com/api/search?q={kw}
/// 返回结构沿用常见约定 `data.merged_by_type`；若是简单数组也算数
/// （见 `ResourceSearch.searchOne` 的兼容解析）。
@MainActor
final class SiteStore: ObservableObject {
    static let shared = SiteStore()

    private let defaults = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard

    private enum SeedKeys { static let seeded = "rc.sites.seeded" }

    /// 用户自定义站点。
    struct Custom: Identifiable, Codable, Hashable {
        var id = UUID()
        var name: String = ""
        /// 含 `{kw}` 占位符的完整地址
        var template: String = ""
        var enabled: Bool = true
    }

    @Published private(set) var customs: [Custom] = []

    init() { reload() }

    func reload() {
        let decoded: [Custom]? = defaults.data(forKey: Keys.custom)
            .flatMap { try? JSONDecoder().decode([Custom].self, from: $0) }
        if let list = decoded, !list.isEmpty {
            customs = list
        } else if !defaults.bool(forKey: "rc.sites.seeded") {
            // 第一次启动：把已验证可用的几个源写成普通条目，
            // 以后就和自己加的一样可以改、可以删（不再有删不掉的「内置」）。
            customs = Self.defaults()
            persist()
        } else {
            // 用户自己把站点全删了：就是空的，不再自动塞回去
            customs = decoded ?? []
        }
        defaults.set(true, forKey: "rc.sites.seeded")
    }

    /// 已验证能回夸克链接的默认资源源。
    /// 只列能稳定搜索/解析的来源；403、导航页、需要验证码或当前无公开帖文的站不强塞进来。
    nonisolated static func defaults() -> [Custom] {
        [
            Custom(name: "好搜库", template: "https://haosouku.com/api/search?kw={kw}"),
            Custom(name: "PanSoo", template: "pansoo:https://pansoo.net/search?q={kw}&type=online"),
            Custom(name: "L9盘搜", template: "l9:https://pan.l9.lc/api/search?kw={kw}"),
            Custom(name: "TG @youxigs", template: "tg:youxigs"),
            Custom(name: "TG @tgwpzy", template: "tg:tgwpzy"),
            Custom(name: "TG @jnjy_5", template: "tg:jnjy_5"),
        ]
    }

    /// 给 `ResourceSearch` 用的站点列表（只含启用的）。
    /// 不走实例状态，直接读 UserDefaults 快照：搜索在后台线程拼站点列表也安全。
    nonisolated static func customSitesSnapshot() -> [ResourceSearch.Site] {
        let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        guard let raw = d.data(forKey: Keys.custom),
              let list = try? JSONDecoder().decode([Custom].self, from: raw) else { return [] }
        return list.filter(\.enabled).compactMap { c in
            let tpl = c.template.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tpl.isEmpty else { return nil }
            let enc = { (kw: String) in kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw }
            // `tg:<频道名>`：公开 Telegram 频道搜索预览，不需要帐号；只采集夸克链接。
            if tpl.hasPrefix("tg:") {
                let channel = String(tpl.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !channel.isEmpty else { return nil }
                return ResourceSearch.Site(key: "telegram:\(channel)", name: c.name,
                                           searchURL: { _ in "https://t.me/s/\(channel)" },
                                           telegramChannel: channel, parserKind: .telegram)
            }
            // PanSoo 的 JSON 搜索页：`pansoo:https://pansoo.net/search?q={kw}&type=online`
            if tpl.hasPrefix("pansoo:") {
                let base = String(tpl.dropFirst(7))
                return ResourceSearch.Site(key: "pansoo:\(c.id.uuidString)", name: c.name,
                                           searchURL: { kw in base.replacingOccurrences(of: "{kw}", with: enc(kw)) },
                                           parserKind: .panSoo)
            }
            // L9 JSON 接口（它的格式跟通用结构不同，走现有专用分支）
            if tpl.hasPrefix("l9:") {
                let base = String(tpl.dropFirst(3))
                return ResourceSearch.Site(key: "l9:\(c.id.uuidString)", name: c.name,
                                           searchURL: { kw in base.replacingOccurrences(of: "{kw}", with: enc(kw)) })
            }
            // `post:https://…` = 用 POST JSON {"kw":…,"res":"all"} 请求（盘搜这类必须 POST 才全）
            if tpl.hasPrefix("post:") {
                let base = String(tpl.dropFirst(5))
                return ResourceSearch.Site(key: "custom:\(c.id.uuidString)", name: c.name,
                                           searchURL: { _ in base },
                                           postBody: { kw in ["kw": kw, "res": "all"] })
            }
            return ResourceSearch.Site(key: "custom:\(c.id.uuidString)", name: c.name) { kw in
                tpl.replacingOccurrences(of: "{kw}", with: enc(kw))
            }
        }
    }

    @discardableResult
    func add(name: String, template: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return "站点名称不能为空" }
        let bareTpl: String
        if t.hasPrefix("post:") { bareTpl = String(t.dropFirst(5)) }
        else if t.hasPrefix("pansoo:") { bareTpl = String(t.dropFirst(7)) }
        else if t.hasPrefix("l9:") { bareTpl = String(t.dropFirst(3)) }
        else if t.hasPrefix("tg:") { bareTpl = "https://t.me/s/" + String(t.dropFirst(3)) }
        else { bareTpl = t }
        guard bareTpl.hasPrefix("http://") || bareTpl.hasPrefix("https://") else { return "地址要以 http(s):// 开头，或使用 tg:频道名" }
        guard t.hasPrefix("post:") || t.hasPrefix("pansoo:") || t.hasPrefix("l9:") || t.hasPrefix("tg:") || t.contains("{kw}") else { return "地址里要包含 {kw}，或使用 tg:频道名" }
        guard URL(string: bareTpl.replacingOccurrences(of: "{kw}", with: "test")) != nil else { return "地址格式不对" }
        customs.append(Custom(name: n, template: t))
        persist()
        return nil
    }

    func remove(id: UUID) {
        customs.removeAll { $0.id == id }
        persist()
    }

    func setEnabled(id: UUID, _ on: Bool) {
        guard let i = customs.firstIndex(where: { $0.id == id }) else { return }
        customs[i].enabled = on
        persist()
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(customs) { defaults.set(d, forKey: Keys.custom) }
    }

    private enum Keys { static let custom = "rc.customSites" }
}
