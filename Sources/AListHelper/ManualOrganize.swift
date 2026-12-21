import Foundation

/// 一集的唯一身份：**季 + 集**。
///
/// 以前全库只用「集号」当键，于是第二季第 1 集会被当成「第一季第 1 集已经存过」直接丢掉。
/// 用户实测：《尚公主》的分享里第一季 1–16 集 + 第二季第 1 集，存进去只剩第一季 2–16 集。
/// 现在一律按 (季, 集) 认，同一集号在不同季里是两个东西。
struct EpKey: Hashable, Comparable, CustomStringConvertible {
    let season: Int
    let episode: Int

    var description: String { text }
    /// 推送里的写法：第二季以上带季号，第一季只写集
    var text: String { season > 1 ? "第 \(season) 季 第 \(episode) 集" : "第 \(episode) 集" }
    /// 文件名里的写法：`s1e01`（和库里现有文件一致：血族 s1e13.mkv、好搭档 (2024) s1e02.mkv）
    var tag: String { String(format: "s%de%02d", season, episode) }

    static func < (lhs: EpKey, rhs: EpKey) -> Bool {
        (lhs.season, lhs.episode) < (rhs.season, rhs.episode)
    }

    /// 文件名 → (季, 集)。认不出集号返回 nil。
    static func from(fileName: String) -> EpKey? {
        guard let ep = ShareRules.episode(from: fileName) else { return nil }
        return EpKey(season: max(1, ShareRules.season(from: fileName)), episode: ep)
    }

    /// 文件名 → (季, 集)，季号优先用所在文件夹的季（`…/s02/01.mkv` 的季是 2）。
    static func from(fileName: String, folderSeason: Int?) -> EpKey? {
        guard let ep = ShareRules.episode(from: fileName) else { return nil }
        let s = folderSeason ?? max(1, ShareRules.season(from: fileName))
        return EpKey(season: max(1, s), episode: ep)
    }
}

/// 转存之后按「**手动改名**」的规则整理（不是定时改名规则，两者不一样）。
///
/// 手动规则（用户定的）：
///   · 剧名文件夹 = 分类目录（剧集/电影）下面那一层，其它层一律不动
///   · 文件名 = `纯剧名 sXXeYY.ext`，季号跟着所在子文件夹走（`第2部`/`【第三季】`/`s02`）
///   · 只改名：不搬文件、不删任何文件、不删目录、不建空的季目录
///   · 电影不做剧集规则；剧集也绝不会被当成电影改（以前 TMDB 一判成 movie 就按片名改，还顺手删东西）
///
/// 定时改名那边保留它自己的一套（要不要搬去剧名根目录、要不要去重删同集，那是定时任务的选择），
/// 这里一步都不做。
enum ManualOrganize {

    /// 目录名里的季号：`第2部` / `第二季` / `s02` / `Season 2` / `【第三季】蓝光原盘…` 都认。
    /// 认不出返回 nil（不猜）。
    static func folderSeason(_ raw: String) -> Int? {
        if let n = seasonIn(raw) { return n }
        // 【第三季】蓝光原盘REMUX… 这种：开头括号里那段才是季
        let patterns = [
            #"^[【\[（(「]([^】\]）)」]{1,40})[】\]）)」]"#,
            #"[【\[（(「]([^】\]）)」]{1,40})[】\]）)」]"#
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
                  let r = Range(m.range(at: 1), in: raw) else { continue }
            if let n = seasonIn(String(raw[r])) { return n }
        }
        return nil
    }

    /// 单个名字里的季号。数字必须贴着「季/部」，或是 S02 / Season 2 / Part 2 这种写法。
    /// `【雪.族 全4季收藏】` 里的「4季」不算季（前面不是分隔符）。
    private static func seasonIn(_ raw: String) -> Int? {
        let text = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        let patterns = [
            "(?i)^s\\s*0*(\\d{1,3})(?![0-9])",
            "(?i)^season\\s*0*(\\d{1,3})(?![0-9])",
            "(?i)part\\s*0*(\\d{1,3})(?![0-9])",
            "第\\s*0*(\\d{1,3})\\s*[季部]",
            "(?:^|[\\s\\[【(（_-])0*(\\d{1,3})\\s*[季部]"
        ]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text),
                  let v = Int(text[r]), v > 0, v < 100 else { continue }
            return v
        }
        if text.contains("季") || text.contains("部") {
            let core = text.replacingOccurrences(of: "第", with: "")
                .replacingOccurrences(of: "季", with: "")
                .replacingOccurrences(of: "部", with: "")
                .replacingOccurrences(of: "【", with: "")
                .replacingOccurrences(of: "】", with: "")
                .trimmingCharacters(in: .whitespaces)
            if let v = ShareRules.chineseNumber(core), v > 0, v < 100 { return v }
        }
        // 注意：「剧名+数字」（绝命毒师2 → 第 2 季）只属于**手动改名**的规则，
        // 定时改名 / 巡检 不套用，这里到此为止。
        return nil
    }

    /// 剧名尾巴上的资源站标签去掉：`绝命毒师1-5季全集+电影 中英双字美剧` → `绝命毒师`。
    static func cleanShowBase(_ raw: String) -> String {
        var s = raw
        let patterns = [
            #"\d+\s*[-~－—]\s*\d+\s*季(全集)?"#,
            #"全\s*\d+\s*季"#,
            #"\d+\s*季(全集)?"#,
            #"全集"#,
            #"\+\s*电影(版)?"#,
            #"电影版"#,
            #"中英双字|中英字幕|中文字幕|双语字幕|简繁字幕|简中|繁中|双字|中字"#,
            #"(美剧|英剧|韩剧|日剧|泰剧|国产剧|港剧|台剧)"#,
            #"(?i)\b(4k|8k|2160p?|1080p?|720p?|hdr|web-?dl|bluray|remux)\b"#
        ]
        for p in patterns {
            s = s.replacingOccurrences(of: p, with: " ", options: .regularExpression)
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " +-_·、,，.。~～"))
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        return s.isEmpty ? raw : s
    }

    struct Result {
        var finalName: String = ""
        var renamed: Bool = false
        var lines: [String] = []
        var note: String = ""
        // 计数（给定时改名的日志/汇总用）
        var renamedCount = 0
        var skippedCount = 0
        var failedCount = 0
        var movedCount = 0
        var removedDirCount = 0
    }

    /// 整理一部剧：改名（文件 + 剧名文件夹），不搬不删。
    /// - Parameters:
    ///   - showName: 现在盘上的剧名（可能是旧写法）
    ///   - officialName: 想要的名字（TMDB 写法）；空就沿用 showName
    @MainActor
    static func organizeTV(showName: String,
                           officialName: String,
                           client: QuarkClient,
                           categoryId: String) async -> Result {
        var out = Result()
        let wanted = officialName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? showName : officialName
        // 只在分类目录里找，**绝不新建目录**：以前「找不到就建一个」正是
        // 「剧集里凭空多出一个同名文件夹」的来源。
        guard let show = await findShowFolder(name: wanted, categoryId: categoryId, client: client) else {
            out.note = "目录不存在（\(wanted)）"
            return out
        }
        return await organize(showFid: show.fid, showName: show.name, officialName: wanted, client: client)
    }

    /// 直接对「已经是剧名」的文件夹整理（定时改名里用户选中的就是剧名文件夹，不走分类目录）。
    @MainActor
    static func organize(showFid: String, showName: String, officialName: String,
                         client: QuarkClient) async -> Result {
        var out = Result()
        var currentName = showName
        let wanted = officialName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? showName : officialName
        if wanted != currentName {
            do {
                try await client.rename(fid: showFid, to: wanted)
                out.lines.append("文件夹 \(currentName) → \(wanted)")
                currentName = wanted
            } catch {
                out.lines.append("文件夹改名失败：\(currentName) → \(wanted)（\(error.localizedDescription)）")
            }
        }
        out.finalName = currentName
        // 文件名基准：**文件夹名原样**（只去掉 {tmdb-…} 这种元数据标记）。
        // 用户的老规矩：「文件夹写什么里面就改什么」——
        // 库里现在就是 `好搭档 (2024) s1e02.mkv`、`我不是大师 (2026) s1e01.mkv`，
        // 所以年份要保留，只把 `{tmdb-123}` 去掉。
        var fileBase = currentName
        if let r = fileBase.range(of: #"\s*\{[^}]*\}\s*$"#, options: .regularExpression) {
            fileBase.removeSubrange(r)
        }
        // 定时 / 巡检 一律按盘上的文件夹名当基准（手动改名才有「手写剧名 + 清尾巴」那套规则）
        fileBase = fileBase.trimmingCharacters(in: .whitespaces)

        var renamed = 0
        var skipped = 0
        var failed = 0
        var moved = 0
        var removedDirs = 0
        var keptByName = 0
        var dedupRemoved = 0
        /// 改名前带有「显式季号证据」的视频 fid（SxxExx / 第N季 / sNN 子目录）。
        /// 用于区分「同一集被误存两个季号」和「真实多季的同集」。
        var originSeasonEvidence: Set<String> = []

        // 1) 先把每一层目录收集出来（季号跟着目录名走）
        struct Folder { let id: String; let season: Int?; let name: String; let depth: Int }
        var folders: [Folder] = [Folder(id: showFid, season: nil, name: currentName, depth: 0)]
        var head = 0
        var visited: Set<String> = [showFid]
        while head < folders.count, folders.count < 200 {
            let folder = folders[head]
            head += 1
            guard let items = try? await client.listAllItems(directoryId: folder.id) else { continue }
            for item in items where item.isDir {
                guard !visited.contains(item.fid) else { continue }
                visited.insert(item.fid)
                guard let season = folderSeason(item.name) ?? folder.season else { continue }
                folders.append(Folder(id: item.fid,
                                      season: season,
                                      name: item.name,
                                      depth: folder.depth + 1))
            }
        }

        // 2) 改名：每一层按自己的季改成「文件夹名 sXeYY.ext」，字幕跟着同集视频走
        for folder in folders {
            let files = ((try? await client.listAllItems(directoryId: folder.id)) ?? []).filter { !$0.isDir }
            let videos = files.filter { TransferService.isVideo($0.name) }
            let season = folder.season
            var videoTargets: [String: String] = [:]      // 原 stem（小写）→ 新 stem
            var episodeTargets: [EpKey: String] = [:]     // (季,集) → 新 stem
            var plans: [(fid: String, from: String, to: String)] = []
            let explicitSeason = #"(?i)[Ss]\d{1,2}\s*[Ee]\d{1,4}|[Ss]eason\s*0*\d{1,2}|(?:第\s*|E[Pp]?\s*)[一二三四五六七八九十两\d]{1,3}\s*[季部]|[\s\[【(（_-]0*\d{1,2}\s*季"#
            for v in videos {
                guard let key = EpKey.from(fileName: v.name, folderSeason: season) else {
                    skipped += 1
                    continue
                }
                if folder.season != nil
                    || v.name.range(of: explicitSeason, options: .regularExpression) != nil {
                    originSeasonEvidence.insert(v.fid)
                }
                let ext = (v.name as NSString).pathExtension
                let stem = "\(fileBase) \(key.tag)"
                let target = ext.isEmpty ? stem : "\(stem).\(ext)"
                videoTargets[((v.name as NSString).deletingPathExtension).lowercased()] = stem
                episodeTargets[key] = stem
                // 已经规范的就跳过：`剧名 s1e02` 和 `剧名 s01e02` 两种写法都算规范，
                // 免得把一整柜已经改好的文件再刷一遍。
                if target == v.name || isNormalizedName(v.name, base: fileBase, key: key) {
                    skipped += 1
                } else {
                    plans.append((v.fid, v.name, target))
                }
            }
            // 字幕跟着同一集的视频改名（同 stem 或同「季+集」）
            for f in files where isSubtitleName(f.name) {
                let ext = (f.name as NSString).pathExtension
                let stem = (f.name as NSString).deletingPathExtension
                var want = videoTargets[stem.lowercased()]
                if want == nil, let key = EpKey.from(fileName: f.name, folderSeason: season) {
                    want = episodeTargets[key]
                }
                guard let baseStem = want else { continue }
                let target = "\(baseStem).\(ext)"
                guard target != f.name else { continue }
                plans.append((f.fid, f.name, target))
            }
            for plan in plans {
                do {
                    try await client.rename(fid: plan.fid, to: plan.to)
                    renamed += 1
                    out.lines.append("\(plan.from) → \(plan.to)")
                } catch {
                    failed += 1
                    out.lines.append("\(plan.from) → \(plan.to)（失败：\(error.localizedDescription)）")
                }
            }
        }

        // 3) 搬进剧名目录：视频 + 字幕都搬到剧名文件夹根上，**原来的子文件夹不要了**。
        //    深的先处理（子目录空了再往上删父目录），只删「真的空了」的目录。
        var rootNames = Set(((try? await client.listAllItems(directoryId: showFid)) ?? []).map(\.name))
        for folder in folders.sorted(by: { $0.depth > $1.depth }) where folder.id != showFid {
            let items = (try? await client.listAllItems(directoryId: folder.id)) ?? []
            let movable = items.filter { !$0.isDir && (TransferService.isVideo($0.name) || isSubtitleName($0.name)) }
            var fids: [String] = []
            for f in movable {
                // 剧名目录里已经有同名文件（同一集的两份）：留着不动，也不删
                if rootNames.contains(f.name) { keptByName += 1; continue }
                fids.append(f.fid)
            }
            if !fids.isEmpty {
                do {
                    try await client.move(fids: fids, to: showFid)
                    moved += fids.count
                    for f in movable where fids.contains(f.fid) { rootNames.insert(f.name) }
                } catch {
                    failed += 1
                    out.lines.append("搬进剧名目录失败：\(folder.name)（\(error.localizedDescription)）")
                }
            }
            // 搬完是空目录（或只剩空子目录）就删掉。
            // 夸克的文件列表有缓存滞后：刚搬走的文件还会在列表里出现一两秒，
            // 这时删目录会被判「非空」。所以要等一下再看，最多试 3 次。
            if await removeFolderIfEmpty(folderId: folder.id, client: client) {
                removedDirs += 1
                out.lines.append("删除空文件夹：\(folder.name)")
            } else {
                let left = (try? await client.listAllItems(directoryId: folder.id)) ?? []
                if !left.isEmpty {
                    out.lines.append("文件夹里还有东西，没删：\(folder.name)（\(left.map(\.name).prefix(4).joined(separator: "、"))）")
                }
            }
        }

        // 4) 改名之后做「同集去重，留最大文件」。
        //    这一步必须在改名之后：转存前的文件名一个叫 `Tokyo.Revengers.S04E12...mkv`、
        //    一个叫 `12.mp4`，改名后才会变成 `剧名 s4e12.mkv` 与 `剧名 s1e12.mp4`，
        //    此时才能确认它们是同一集的两份。只删重复、绝不丢集。
        let finalFiles = ((try? await client.listAllItems(directoryId: showFid)) ?? []).filter { !$0.isDir }
        struct DedupCand { let item: QuarkItem; let key: EpKey; let hasSeasonEvidence: Bool }
        let cands: [DedupCand] = finalFiles.compactMap { f in
            guard TransferService.isVideo(f.name), let key = EpKey.from(fileName: f.name) else { return nil }
            return DedupCand(item: f, key: key, hasSeasonEvidence: originSeasonEvidence.contains(f.fid))
        }
        var deleteFids: Set<String> = []
        // 4a. 同季同集：留体积最大的一份
        var byKey: [EpKey: DedupCand] = [:]
        for c in cands {
            if let prev = byKey[c.key] {
                if c.item.size > prev.item.size {
                    deleteFids.insert(prev.item.fid)
                    byKey[c.key] = c
                } else {
                    deleteFids.insert(c.item.fid)
                }
            } else {
                byKey[c.key] = c
            }
        }
        // 4b. 跨季同集：裸集号文件（如 `12.mp4`）没有季号证据，被默认落成 s1e12；
        //     同集号另有一份带显式季号的版本（如 `S04E12` → s4e12）。
        //     这正是「同一集被误存成 s1e12 和 s4e12」的情况，留体积大的那份。
        //     两边都带显式季号时视为真实多季，不碰。
        let byEpisode = Dictionary(grouping: byKey.values, by: { $0.key.episode })
        for (_, group) in byEpisode where group.count > 1 {
            let bare = group.filter { !$0.hasSeasonEvidence && $0.key.season == 1 }
                .max(by: { $0.item.size < $1.item.size })
            let explicit = group.filter { $0.hasSeasonEvidence && $0.key.season >= 2 }
                .max(by: { $0.item.size < $1.item.size })
            guard let b = bare, let e = explicit else { continue }
            let loser = b.item.size >= e.item.size ? e : b
            deleteFids.insert(loser.item.fid)
        }
        // 同名字幕跟着被删掉的集一起清掉
        let removedStems = Set(finalFiles.filter { deleteFids.contains($0.fid) }
            .map { ($0.name as NSString).deletingPathExtension })
        for f in finalFiles where isSubtitleName(f.name)
            && removedStems.contains((f.name as NSString).deletingPathExtension) {
            deleteFids.insert(f.fid)
        }
        if !deleteFids.isEmpty, (try? await client.delete(fids: Array(deleteFids))) != nil {
            dedupRemoved = deleteFids.count
            out.lines.append("同集去重：删掉 \(dedupRemoved) 个较小/重复文件（保留每集最大的一份）")
            DistLog.write("dedupe-after-rename \(currentName): 删掉 \(dedupRemoved) 个重复文件")
        }

        out.renamed = failed == 0
        out.renamedCount = renamed
        out.skippedCount = skipped
        out.failedCount = failed
        out.movedCount = moved
        out.removedDirCount = removedDirs
        var summary = "改名 \(renamed) 个"
        if skipped > 0 { summary += "，已规范 \(skipped) 个" }
        if moved > 0 { summary += "，搬进剧名目录 \(moved) 个" }
        if removedDirs > 0 { summary += "，删空文件夹 \(removedDirs) 个" }
        if keptByName > 0 { summary += "，重名没搬 \(keptByName) 个" }
        if dedupRemoved > 0 { summary += "，去重删 \(dedupRemoved) 个" }
        if failed > 0 { summary += "，失败 \(failed) 个" }
        out.note = "\(currentName)：\(summary)"
        return out
    }

    /// `/kauke/剧集` 这种路径换成网盘里的目录 fid（从根开始一层层按名字找，**找不到就返回 nil，绝不建目录**）。
    @MainActor
    static func fid(ofPath path: String, client: QuarkClient, rootId: String) async -> String? {
        var comps = path.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        if let i = comps.firstIndex(where: { $0.lowercased() == "kauke" }) {
            comps = Array(comps[(i + 1)...])
        }
        var current = rootId
        for comp in comps {
            guard let items = try? await client.listAllItems(directoryId: current),
                  let hit = items.first(where: { $0.isDir && $0.name == comp }) else { return nil }
            current = hit.fid
        }
        return current
    }

    /// 空文件夹删除（带重试）：夸克列表会滞后，直接删常常被判「非空」。
    static func removeFolderIfEmpty(folderId: String, client: QuarkClient, attempts: Int = 4) async -> Bool {
        for attempt in 0..<attempts {
            let left = (try? await client.listAllItems(directoryId: folderId)) ?? []
            if left.isEmpty {
                if (try? await client.delete(fids: [folderId])) != nil { return true }
            }
            if attempt < attempts - 1 {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
        return false
    }

    /// 名字是不是已经是「剧名 + 同一季同一集」：`剧名 s1e02` / `剧名 s01e02` 都算规范。
    /// 季和集都要对得上，否则（例如把第一季的文件放进第二季文件夹）照样改。
    static func isNormalizedName(_ name: String, base: String, key: EpKey) -> Bool {
        let stem = (name as NSString).deletingPathExtension
        let escaped = NSRegularExpression.escapedPattern(for: base)
        let pattern = "^" + escaped + #"\s*[sS](\d{1,3})\s*[eE](\d{1,4})$"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
              let rs = Range(m.range(at: 1), in: stem),
              let re2 = Range(m.range(at: 2), in: stem),
              let s = Int(stem[rs]), let e = Int(stem[re2]) else { return false }
        return s == key.season && e == key.episode
    }

    /// 在分类目录里找这部剧的文件夹（只找，不建）。
    @MainActor
    static func findShowFolder(name: String, categoryId: String, client: QuarkClient) async -> QuarkItem? {
        let dirs = ((try? await client.listAllItems(directoryId: categoryId)) ?? []).filter(\.isDir)
        if let same = dirs.first(where: { $0.name == name }) { return same }
        let key = TransferService.familyKey(name)
        let matches = dirs.filter { d in
            if ShareRules.folderIsShow(d.name, show: name) { return true }
            let k = TransferService.familyKey(d.name)
            guard !k.isEmpty, !key.isEmpty else { return false }
            return k == key || k.hasPrefix(key) || key.hasPrefix(k)
        }
        // 有多个同名目录时不在这里动它们（合并是另一件事），取名字最短的那个
        return matches.min(by: { $0.name.count < $1.name.count })
    }

    static func isSubtitleName(_ name: String) -> Bool {
        ["sup", "ass", "srt", "ssa", "vtt", "sub", "idx"].contains((name as NSString).pathExtension.lowercased())
    }
}