import Foundation
import Combine

/// 推荐页各榜单的「健康检查」。
///
/// 榜单数据是从别人家的网页/接口抓的，抓取规则随时可能失效（页面改版、接口加签名、
/// 反爬升级）。这里每天自检一次：
///   * 还能拿到数据 → 记下「今天还正常」，推荐页照常显示；
///   * 拿不到了 → 发一条 Bark 通知，推荐页那一块直接显示
///     「HTML 失效，建议重新抓取」，而不是白屏让人以为是程序坏了。
///
/// 自检结果存在 UserDefaults，重启后还在；每天最多查一次（也允许手动「立即检测」）。
@MainActor
final class RankHealth: ObservableObject {
    static let shared = RankHealth()

    /// 一个数据源的自检结论
    struct Report: Codable, Equatable {
        var key: String                 // bilibili / douban / tmdb …
        var name: String                // 「B 站国创榜」
        var ok: Bool
        var count: Int                  // 这一次拿到了多少条
        var checkedAt: Date = Date()
        var message: String = ""        // 失败原因（给用户看，简短）
    }

    @Published private(set) var reports: [String: Report] = [:]

    private let defaults = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
    private var timer: Timer?
    private let storeKey = "rc.rank.health"
    private let lastCheckKey = "rc.rank.health.lastCheck"

    private init() {
        if let data = defaults.data(forKey: storeKey),
           let list = try? JSONDecoder().decode([Report].self, from: data) {
            reports = Dictionary(uniqueKeysWithValues: list.map { ($0.key, $0) })
        }
    }

    func report(_ key: String) -> Report? { reports[key] }

    /// 这个源现在是不是坏的（有记录、且是失败）
    func isBroken(_ key: String) -> Bool { reports[key]?.ok == false }

    /// 该源「建议重新抓取」的提示语。没记录或是好的就返回 nil。
    func brokenText(_ key: String) -> String? {
        guard let r = reports[key], !r.ok else { return nil }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return "\(r.name) 的抓取规则好像失效了（\(f.string(from: r.checkedAt)) 检测）\nHTML 失效，建议重新抓取。\(r.message)"
    }

    /// 启动时挂上：每天检查一次。第一次启动会在 90 秒后查一轮（避开开机网络还没起来）。
    func start() {
        timer?.invalidate()
        scheduleNext(delay: 90)
    }

    private func scheduleNext(delay: TimeInterval = 24 * 3600) {
        timer?.invalidate()
        let t = Timer(timeInterval: max(30, delay), repeats: false) { [weak self] _ in
            Task { @MainActor in
                await self?.checkAll(announce: true)
                self?.scheduleNext()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 今天查过没有（避免一天里反复查）
    private var checkedToday: Bool {
        guard let d = defaults.object(forKey: lastCheckKey) as? Date else { return false }
        return Calendar.current.isDateInToday(d)
    }

    /// 查全部数据源。`announce` = 失效要发 Bark（每天定时那次才发，手动点的时候也发）。
    @discardableResult
    func checkAll(announce: Bool = true, force: Bool = false) async -> [Report] {
        if checkedToday && !force && !reports.isEmpty { return Array(reports.values) }

        var out: [Report] = []
        out.append(await Self.checkBilibili())

        reports = Dictionary(uniqueKeysWithValues: out.map { ($0.key, $0) })
        if let data = try? JSONEncoder().encode(out) { defaults.set(data, forKey: storeKey) }
        defaults.set(Date(), forKey: lastCheckKey)
        DistLog.write("rank-health " + out.map { "\($0.key)=\($0.ok ? "ok" : "FAIL")/\($0.count)" }.joined(separator: " "))

        if announce, let bad = out.first(where: { !$0.ok }) {
            Bark.push(title: "《\(bad.name)》抓取失效了",
                      body: "推荐页这一块会显示「HTML 失效，建议重新抓取」。原因：\(bad.message.isEmpty ? "拿不到数据" : bad.message)",
                      group: "资源中心")
        }
        return out
    }

    // MARK: - 各个源

    /// B 站国创榜：接口返回 `result.list`，至少要有 1 部才算活。
    static func checkBilibili() async -> Report {
        let items = await ResourceSearch.bilibiliGuochuang(page: 1)
        return Report(key: "bilibili", name: "B 站国创榜",
                      ok: !items.isEmpty, count: items.count,
                      message: items.isEmpty ? "接口没返回条目（可能改版或反爬）" : "")
    }
}
