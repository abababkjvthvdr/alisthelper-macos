import Foundation

/// 国内平台「动漫 / 剧集 / 电影」榜单的**排序能力**说明与统一排序。
///
/// 推荐页有四个排序：热度 / 评分 / 更新时间 / 上映时间。各家平台能给的字段不一样，
/// 以前是「拿不到就当 0」，于是爱奇艺、优酷在「评分」榜里排出来的顺序看起来是随机乱排的。
/// 这里把规则写死，保证**每个排序都是真按那个字段排**，拿不到该字段的条目明确沉底，
/// 并在界面上告诉用户这一家缺什么字段。
///
/// | 平台 | 热度 | 评分 | 更新时间 | 上映时间 |
/// | --- | --- | --- | --- | --- |
/// | B 站 | 国创榜名次（真实播放量） | `rating` | `new_ep.index_show` 里的集数 | — |
/// | 腾讯 | 频道书架顺序 | — | `episode_updated` 集数 | `publish_date` |
/// | 爱奇艺 | 热播榜名次 | `sns_score` | — | `showDate` |
/// | 优酷 | 正在热播顺序 | — | `lbTexts` 集数 | — |
///
/// 「更新」= 更新到了第几集（在更新的比已完结的更靠前）；「上映」= 首播年份。
enum PlatformSort {

    /// 某一家的某个排序能不能真排；不能的话界面上要写清楚
    static func coverage(_ source: PlatformRank.Source, ranking: Recommendations.Ranking) -> String? {
        switch (source, ranking) {
        case (.bilibili, .release): return "B 站不提供上映时间"
        case (.tencent, .rating): return "腾讯不提供评分"
        case (.youku, .rating): return "优酷不提供评分"
        case (.youku, .release), (.iqiyi, .release): return nil   // 优酷没有年份，交给 score 沉底规则
        case (_, .updated) where source == .iqiyi || source == .tencent: return nil
        default: return nil
        }
    }

    /// 按排序规则给一条条目算「越大越靠前」的比较键。
    /// 返回 nil 表示这家在这个排序下没有可靠字段 —— 统一沉到最后。
    static func key(_ item: PlatformRank.Item, ranking: Recommendations.Ranking) -> Double? {
        switch ranking {
        case .popular:
            // 热度只认「榜单模块」里的名次（B 站国创榜 / 腾讯热播书架 / 爱奇艺热播榜 / 优酷正在热播）。
            // 频道页里的运营位、分类横条不参与排名。
            guard item.inRank, item.rankInSource > 0 else { return nil }
            return -Double(item.rankInSource)
        case .rating:
            // 评分只认真实评分；0 分（没有评分）不能混进高分里，沉底
            return item.score > 0 ? item.score : nil
        case .updated:
            // 剧集 / 动漫：「更新到了第几集」为准（在更新的 > 已完结的 > 没有进度信息的）
            if item.category != "电影" {
                return item.episodeHint.isEmpty ? nil : Double(progress(item.episodeHint))
            }
            // 电影没有「更新」这回事：按上映时间新的在前
            return Int(item.year).map { Double($0) }
        case .release:
            guard let y = Int(item.year), y > 1900 else { return nil }
            // 同年再按热度名次
            return Double(y) * 1000 - Double(max(0, item.rankInSource))
        }
    }

    /// 「更新至第199话 / 更新至1279话 / 26话全 / 全12话」→ 更新到了第几集。
    /// 已完结返回 0（在更新的排在前面）。
    static func progress(_ hint: String) -> Int {
        let s = hint.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return 0 }
        let finished = s.contains("全") && !s.contains("更新")
        guard let r = s.range(of: #"\d+"#, options: .regularExpression) else { return 0 }
        let n = Int(s[r]) ?? 0
        return finished ? 0 : n
    }

    /// 一家内部按排序规则重排：
    /// 有该字段的按字段降序，**没有该字段的整组沉到后面**（而不是拿 0 混进去乱排）
    static func sort(_ items: [PlatformRank.Item], by ranking: Recommendations.Ranking) -> [PlatformRank.Item] {
        items.enumerated().sorted { a, b in
            let ka = key(a.element, ranking: ranking)
            let kb = key(b.element, ranking: ranking)
            switch (ka, kb) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// 推荐页「来源」那一行的后缀：说明这次排序哪些平台缺席 / 数据不全
    static func note(_ sources: [PlatformRank.Source], ranking: Recommendations.Ranking) -> String {
        if ranking == .popular { return "" }
        var missing: [String] = []
        for s in sources {
            switch (s, ranking) {
            case (.bilibili, .release), (.tencent, .rating), (.youku, .rating):
                missing.append(s.rawValue)
            case (.youku, .release):
                missing.append(s.rawValue)
            case (.tencent, .updated), (.iqiyi, .updated):
                break                                  // 两家都有「更新至 N 集」，只是爱奇艺首页榜里有时没有这一行
            default: break
            }
        }
        return missing.isEmpty ? "" : "（\(missing.joined(separator: "、"))没有这个字段，已排在最后）"
    }
}
