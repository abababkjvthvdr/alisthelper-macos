import Foundation

// 动漫海报元数据：手动验证脚本（只读真实 B 站接口，不碰 App 状态）
//   cd work/macsrc
//   xcrun swiftc -module-cache-path .tmpcache/mc Sources/AListHelper/AnimePoster.swift \
//     Sources/AListHelper/ResourceSearch.swift .tmpcache/preview2.swift Tools/AnimePosterPreview.swift \
//     -parse-as-library -o .tmpcache/animapreview && .tmpcache/animapreview

@main
struct AnimePosterPreview {
    static func main() async {
        let rank = await AnimePoster.rankList(page: 1)
        print("=== 国创榜 page1：\(rank.count) 条 ===")
        for it in rank {
            print("·", it.title, "|", it.episodeHint, "|", it.score, "|", it.year, "|", it.category,
                  "|", it.toHotItem().id, "|", it.cover.prefix(64))
        }
        let page2 = await AnimePoster.rankList(page: 2)
        print("=== page2 首条：", page2.first.map { "\($0.title) \($0.episodeHint)" } ?? "（空）")

        for kw in ["凡人修仙传", "灵笼", "斗罗大陆"] {
            let hits = await AnimePoster.search(keyword: kw)
            print("=== search \(kw) → \(hits.count) 条")
            for h in hits.prefix(3) {
                print("   ", h.title, "| sid", h.seasonId, "|", h.episodeHint, "|", h.score,
                      "|", h.year, "|", h.styles, "| 简介:", h.overview.prefix(24),
                      "| 声优:", h.castList.first ?? "-")
            }
        }

        if let d = await AnimePoster.detail(seasonId: 28747) {
            print("=== detail 28747 total=\(d.total) 简介=\(d.evaluate.prefix(30))")
        }
        if let first = rank.first {
            let e = await AnimePoster.enrich(first)
            print("=== enrich", e.title, "| 简介:", e.overview.prefix(30), "| 声优:", e.castList.prefix(2), "| 总集数:", e.totalEpisodes)
        }
    }
}
