import Foundation

/// 每日统计：记录每部剧当天的改名/删除/失败，00:30 汇总推送
enum DailyReport {
    struct Item: Codable {
        var renamed = 0
        var skipped = 0
        var removed = 0
        var failed = 0
    }

    static let storeKey = "dailyReport"
    static let storeDayKey = "dailyReportDay"

    private static func today() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    static func load() -> [String: Item] {
        let d = UserDefaults.standard
        guard d.string(forKey: storeDayKey) == today(),
              let data = d.data(forKey: storeKey),
              let v = try? JSONDecoder().decode([String: Item].self, from: data) else { return [:] }
        return v
    }

    static func add(show: String, renamed: Int, skipped: Int, removed: Int, failed: Int) {
        var map = load()
        var it = map[show] ?? Item()
        it.renamed += renamed; it.skipped += skipped; it.removed += removed; it.failed += failed
        map[show] = it
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: storeKey)
            UserDefaults.standard.set(today(), forKey: storeDayKey)
        }
    }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: storeKey)
        UserDefaults.standard.set(today(), forKey: storeDayKey)
    }

    /// 生成当日汇总文本
    static func summary() -> String {
        let map = load()
        guard !map.isEmpty else { return "今天没有任务执行" }
        var lines: [String] = []
        var tR = 0, tFail = 0, tRem = 0
        for (show, it) in map.sorted(by: { $0.key < $1.key }) {
            tR += it.renamed; tFail += it.failed; tRem += it.removed
            var parts: [String] = []
            if it.renamed > 0 { parts.append("改名 \(it.renamed)") }
            if it.removed > 0 { parts.append("删重复 \(it.removed)") }
            if it.skipped > 0 { parts.append("跳过 \(it.skipped)") }
            parts.append("失败 \(it.failed)")
            lines.append("· \(show)：\(parts.joined(separator: "，"))")
        }
        var head = "共 \(map.count) 部剧，改名 \(tR) 个，失败 \(tFail) 个"
        if tRem > 0 { head += "，删除重复 \(tRem) 个" }
        return head + "\n" + lines.joined(separator: "\n")
    }
}
