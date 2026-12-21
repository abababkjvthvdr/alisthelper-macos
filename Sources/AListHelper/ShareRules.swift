import Foundation

/// 「这次要存哪些文件」的判断——整个保存对不对，全压在这一步。
///
/// 用户的规矩（原话）：
///   - 完美世界的分享里只能存完美世界，别的剧、apk、图片一律不要
///   - 只识别：中文 / 英文+中文 / 中间有符号 / 中英文混合 的剧名（纯拼音缩写不算）
///   - 集号只认明确写法：`269-4K.mp4`、`S01E05`、`第12集`、`EP05`；`4K`、`2160p` 不是集号
///   - 选了「只存这几集 / 从第几集起」就只存那几集
///
/// 以前这套判断散落在 transfer / acquire / tidy 三处，各自一份规则，
/// 所以「存进来了但不是这部剧」「选了 285 却存了 269」这类问题反复出现。
/// 现在只有这一份：转存前用它筛文件（不会把垃圾拉进网盘），
/// 转存后再用它收拾目录（万一漏了就删掉）。
enum ShareRules {
    // MARK: - 集号

    /// 从文件名里认集号；认不出（没说第几集）返回 nil。
    /// 只认明确的写法，最后才用「开头/结尾的纯数字」，并且排除 4K/1080p/2160p 这类画质词。
    static func episode(from name: String) -> Int? {
        var stem = (name as NSString).deletingPathExtension
        // 「第 N 季」里的 N 是季号，不是集号：`遮天 第2季 05.mp4` 的集号是 5，不是 2。
        // 先把「第N季 / S2 / Season 2 / 2季」这段刨掉，再找集号。
        stem = stem.replacingOccurrences(of: #"[Ss](?:eason)?\s*\d{1,2}(?=\s|[-_.]|$)"#,
                                         with: " ", options: [.regularExpression, .caseInsensitive])
        stem = stem.replacingOccurrences(of: #"第\s*[一二三四五六七八九十两\d]{1,3}\s*[季部]"#,
                                         with: " ", options: .regularExpression)
        stem = stem.replacingOccurrences(of: #"[\s\[【(（_-]\d{1,2}\s*季"#,
                                         with: " ", options: .regularExpression)
        // 网盘对重复文件会自动加末尾的「(1)/（1）」副本标记（半角/全角括号都算）。
        // 例：`05（1）` / `火旺 05 (1)` 里的「(1)」不是集号，去掉后再认集号，
        // 否则 `05（1）` 会被当成「认不出集号」而跳过、不改名。
        stem = stem.replacingOccurrences(of: #"\s*[（(]\s*\d{1,2}\s*[）)]\s*$"#,
                                         with: " ", options: [.regularExpression])
        // 只排除真正的分辨率/编码数字。注意：8、10、2、4 是正常集号（第 8 集、第 10 集），不能当噪声。
        func isNoise(_ v: Int) -> Bool {
            [2160, 1440, 1080, 720, 576, 480, 360, 265, 264].contains(v)
        }
        // 0. 整个文件名就是一个数字：`2.mp4`、`287.mp4`、`1.mp4`
        //    在「完美世界」的目录里，这就是第 2 集 —— 集号，不是外来文件。
        if let n = Int(stem.trimmingCharacters(in: .whitespaces)), n > 0, n < 3000 { return n }
        let patterns: [(String, Bool)] = [
            (#"[Ss]\d{1,2}\s*[Ee](\d{1,4})"#, false),                       // s01e05
            (#"\bE[Pp]?\.?\s*0*(\d{1,4})(?![\dPp])"#, false),              // EP05 / E05（Swift 不认 Python 的 `EP?`）
            (#"第\s*0*(\d{1,4})\s*[集话話期季]"#, false),                    // 第12集
            (#"(?:^|[\s\[【(（_\-])0*(\d{1,4})\s*[集话話]"#, false),          // 完美世界 12集
            // 「数字 + 繁/简/国/粤/字」字幕语言标记：`11繁.mp4` = 第 11 集、`繁2.mkv` = 第 2 集。
            // 用户原话：「繁多少多少的也是多少集，繁1就是第一集，繁2就是第二集」。
            // 这些字是字幕/配音标记，不是集号也不是别的剧名；数字才是集号。
            // 必须放在「开头纯数字」规则之前，否则 `11繁` 的数字后紧跟汉字，普通规则认不出。
            (#"(?:^|[\s\[【(（_\-])0*(\d{1,4})\s*[繁简国粤国字]"#, false),   // 11繁 / 05简体 / 08国语
            (#"^[繁简国粤字]体?\s*0*(\d{1,4})(?!\d)"#, false),                // 繁1 / 简2 / 字05 / 简体05
            (#"^0*(\d{1,4})(?=\s*[-_.\s]|$)"#, true),                        // 269-4K / 269.mp4
            (#"[-_\s]0*(\d{1,4})(?!\d)"#, true),                             // 完美世界 269-4K / xxx-269
            // 剧名（中英文/符号）+ 空格 + 集号 + 结尾：`我推的孩子 08.mp4`、`Spy×Family 07.mkv`
            (#"[\s\]】)）_\-·]0*(\d{1,4})\s*$"#, true),                    // 我推的孩子 08
        ]
        for (pattern, numericOnly) in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
                  let r = Range(m.range(at: 1), in: stem),
                  // `08` 这种前导零要单独处理（Int("08") 在某些情况下会被当八进制）
                  let v = Int(String(stem[r]).filter(\.isNumber)), v > 0, v < 3000 else { continue }
            if numericOnly && isNoise(v) { continue }
            return v
        }
        return nil
    }

    /// 从文件名里认「第几季」。认不出返回 1（以前所有剧都当成第一季）。
    ///   `完美世界 S02E05` → 2    `诛仙 第3季 09.mp4` → 3    `遮天 第二季.mp4` → 2
    static func season(from name: String) -> Int {
        let stem = (name as NSString).deletingPathExtension
        let patterns: [String] = [
            #"[Ss](\d{1,2})\s*[Ee]\d{1,4}"#,          // S02E05
            #"[Ss]eason\s*0*(\d{1,2})"#,               // Season 2
            #"(?:第\s*|E[Pp]?\s*)([一二三四五六七八九十两\d]{1,3})\s*[季部]"#,  // 第3季 / 第三季
            #"[\s\[【(（_-]0*(\d{1,2})\s*季"#,        // 遮天 2季
        ]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = re.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) else { continue }
            // 中文数字单独处理（第「三」季）
            if pattern.contains("一二三") {
                guard let r = Range(m.range(at: 1), in: stem) else { continue }
                let raw = String(stem[r])
                if let n = Int(raw), n > 0, n < 100 { return n }
                if let n = chineseNumber(raw) { return n }
                continue
            }
            guard let r = Range(m.range(at: 1), in: stem),
                  let n = Int(stem[r]), n > 0, n < 100 else { continue }
            return n
        }
        return 1
    }

    /// 从资源站外层标题里的「篇名」推断季号。
    ///
    /// 资源站常把篇章当季发（`东京复仇者三天战争篇` = 第 4 季），而分享里的文件
    /// 往往只叫 `12.mp4`，没有季号 → 只靠文件名会落成 s01e12。
    /// 显式「第N季 / SxxExx」优先走 season(from:)，这里只补「篇名」这种没有季号的情况。
    static func seasonHint(fromArcTitle title: String) -> Int? {
        let explicit = #"(?i)[Ss]\d{1,2}\s*[Ee]\d{1,4}|[Ss]eason\s*0*\d{1,2}|(?:第\s*|E[Pp]?\s*)[一二三四五六七八九十两\d]{1,3}\s*[季部]|[\s\[【(（_-]0*\d{1,2}\s*季"#
        if title.range(of: explicit, options: .regularExpression) != nil {
            let s = season(from: title)
            return s > 0 ? s : nil
        }
        let cleaned = title.replacingOccurrences(of: " ", with: "")
        // 篇名 → 季号（平台 / 资源站分季口径；TMDB 把全剧并成一季时尤其有用）
        let arcMap: [(String, Int)] = [
            ("三天战争篇", 4),
            ("血色万圣节篇-决战", 3),
            ("血色万圣节篇-命运", 2),
            ("血色万圣节篇", 2),
        ]
        for (arc, n) in arcMap where cleaned.contains(arc) { return n }
        return nil
    }

    /// 「三」「十二」「二十五」→ 数字
    static func chineseNumber(_ s: String) -> Int? {
        let digits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5,
                                        "六": 6, "七": 7, "八": 8, "九": 9]
        if s == "十" { return 10 }
        var total = 0, cur = 0
        for ch in s {
            if let d = digits[ch] { cur = d; continue }
            if ch == "十" { total += (cur == 0 ? 1 : cur) * 10; cur = 0; continue }
            if ch == "百" { total += (cur == 0 ? 1 : cur) * 100; cur = 0; continue }
            return nil
        }
        return total + cur
    }

    /// 文件名里的「第几季 + 第几集」：`遮天 S02E05.mp4` → (2, 5)
    static func seasonEpisode(from name: String) -> (season: Int, episode: Int?) {
        (season(from: name), episode(from: name))
    }

    // MARK: - 剧名

    static func isCJK(_ ch: Character) -> Bool {
        guard let v = ch.unicodeScalars.first?.value else { return false }
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v)
    }

    /// 目录名 → 纯剧名：`完美世界 (2021) {tmdb-124003}` → `完美世界`
    static func pureName(_ folderName: String) -> String {
        var s = folderName
        s = s.replacingOccurrences(of: #"\s*\{[^}]*\}"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s*[\[【(（]\s*(19|20)\d{2}\s*[\]】)）]\s*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s*(第.{1,3}[季部]|Season\s*\d+)"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 比对用：只留汉字和字母数字。
    /// 资源站的文件夹名常被加分隔符/打散：`完丨-丨丨-M丨-S-界（4K）` 就是「完美世界」，
    /// 所以这里把 `丨-—_ ·|/`、空格、括号全去掉再比。
    static func key(_ name: String) -> String {
        var letters = pureName(name).lowercased()
        // 画质词不是剧名的一部分：`完ms界4k` → `完ms界`
        for q in ["2160p", "1080p", "720p", "4k", "8k", "hdr", "uhd", "webdl", "web-dl", "bluray"] {
            letters = letters.replacingOccurrences(of: q, with: "")
        }
        // 资源站会把名字打散：`完丨-丨丨-M丨-S-界`。这些东西先去掉：
        // `丨`（看着像分隔线，其实是汉字 U+4E28）、`·`、`—`、全角括号、`…`
        for noise in ["丨", "·", "•", "—", "–", "…", "【", "】", "（", "）", "(", ")", "[", "]",
                      "-", "_", " ", ".", "＆", "&", "/", "｜", "|"] {
            letters = letters.replacingOccurrences(of: noise, with: "")
        }
        return String(letters.filter { ch in
            if ch.isASCII { return ch.isLetter || ch.isNumber }
            return isCJK(ch)
        })
    }

    /// 「这个文件夹里装的是不是这部剧」：打散写法也算。
    ///   `完丨-丨丨-M丨-S-界（4K）` vs `完美世界` → 是
    ///   `诛仙 第四季` vs `完美世界` → 不是
    /// 这些是分类目录名，不能拿来当「剧名」比：`剧集`、`电影`、`动漫`、`TV`、`Movies`
    static func isGenericFolderName(_ name: String) -> Bool {
        let k = key(name)
        // 分类目录名，以及它们的变体（`剧集`、`剧集1`、`TV Shows`…）
        let exact = ["剧集", "电影", "动漫", "国漫", "动画", "综艺", "连续剧", "tv", "movie", "movies",
                     "anime", "shows", "series", "电视剧", "tvshows", "动漫剧集"]
        if exact.contains(k) { return true }
        return exact.contains(where: { k.hasPrefix($0) && k.count <= $0.count + 2 })
    }

    static func folderIsShow(_ folder: String, show: String) -> Bool {
        let a = key(folder)
        let b = key(show)
        guard b.count >= 2, a.count >= 2 else { return true }
        if a == b || a.contains(b) || b.contains(a) { return true }
        // 首字 + 末字都在，中间被打成拼音首字母：`完ms界`（完...界）就是「完美世界」
        let wantCN = String(b.filter { isCJK($0) })
        guard wantCN.count >= 3, let first = wantCN.first, let last = wantCN.last else { return false }
        return a.first == first && a.last == last && a.count >= wantCN.count - 1 && a.count <= wantCN.count + 4
    }

    // MARK: - 名字像不像这部剧（分档打分）

    /// 形近字伪装表：分享者把剧名换成同音/同形/偏旁拆开的字来躲审查。
    ///
    /// 用户的要求：「形近字伪装算这部剧，完全无关的不算」。
    ///   `糘唫釵` → `嫁金钗`（糘≈嫁 同音，唫≈金，釵≈钗 繁体）
    ///   `佡屰` → `仙逆`（佡≈仙，屰≈逆 的古字）
    ///   `苍` → `天`（`一斩苍穹` 里 `一Z苍Q` 的变体来源于此）
    ///
    /// 只收「和原字长得像或读音像」的，收得太宽会把无关的剧也算进来。
    static let homoglyphs: [Character: Character] = [
        // 嫁
        "糘": "嫁", "嫁": "嫁", "稼": "嫁", "加": "嫁",
        // 金
        "唫": "金", "钅": "金", "鑫": "金",
        // 钗
        "釵": "钗", "叉": "钗", "扠": "钗", "杈": "钗", "衩": "钗",
        // 仙
        "佡": "仙", "仟": "仙", "僊": "仙",
        // 逆
        "屰": "逆", "甡": "逆", "遂": "逆",
        // 完
        "唍": "完", "姩": "完",
        // 美
        "镁": "美", "渼": "美",
        // 世
        "丗": "世", "卋": "世",
        // 界
        "堺": "界", "畍": "界",
        // 天
        "苍": "天", "兲": "天", "添": "天",
        // 斗
        "鬥": "斗", "鬬": "斗",
        // 破
        "坡": "破", "頗": "破",
        // 苍
        "仓": "苍", "滄": "苍", "蒼": "苍",
        // 穹
        "窮": "穹", "穷": "穹",
    ]

    /// 把剧名里的字按形近字表**还原成标准写法**，再和外面名字比。
    /// `J 糘唫釵` → `J 嫁金钗` → 能认出中间是「嫁金钗」。
    static func unmask(_ s: String) -> String {
        String(s.map { homoglyphs[$0] ?? $0 })
    }

    /// 汉字 → 拼音首字母（用系统转写，不装库）。
    static func initialOf(_ ch: Character) -> String {
        initialMap[ch].map(String.init) ?? (ch.isASCII ? String(ch).lowercased() : "")
    }

    /// 整串剧名的拼音首字母：`完美世界` → `wmsj`。
    static func initials(_ s: String) -> String {
        String(s.compactMap { ch -> Character? in
            guard isCJK(ch) else { return nil }
            return initialOf(ch).first
        })
    }

    private static let initialMapBuild: [Character: Character] = {
        // 常用汉字表：用系统拼音转写一次，缓存住（不联网、不装库）
        var map: [Character: Character] = [:]
        let mutable = NSMutableString()
        var chars: [Character] = []
        // 只处理会被拿来当剧名的常用字范围
        for v in 0x4E00...0x9FA5 {
            if let u = UnicodeScalar(v) {
                chars.append(Character(u))
            }
        }
        for ch in chars { mutable.append(String(ch)) }
        let cf = mutable as CFMutableString
        CFStringTransform(cf, nil, kCFStringTransformToLatin, false)
        CFStringTransform(cf, nil, kCFStringTransformStripDiacritics, false)
        let parts = (cf as String).split(separator: " ")
        guard parts.count == chars.count else { return map }
        for (ch, p) in zip(chars, parts) {
            if let first = p.first { map[ch] = first }
        }
        return map
    }()

    private static let initialMap: [Character: Character] = initialMapBuild

    /// 汉字 → 拼音（无声调）：`慌` → `huang`。
    static func pinyinOf(_ ch: Character) -> String {
        if let hit = pinyinCache[ch] { return hit }
        let m = NSMutableString(string: String(ch)) as CFMutableString
        CFStringTransform(m, nil, kCFStringTransformToLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
        let out = (m as String).trimmingCharacters(in: .whitespaces).lowercased()
        pinyinCache[ch] = out
        return out
    }
    private static var pinyinCache: [Character: String] = [:]

    /// 声母相近的组：`世 shi` 和 `慌 huang` 被写混，就是靠这个认出来的。
    /// 拼音首字母里 sh/zh/ch 都只取第一个字母（s/z/c），所以这里用的都是单字母。
    private static let fuzzyInitialGroups: [Set<Character>] = [
        ["s", "h", "x", "c", "z"], ["z", "j", "s"], ["c", "q", "s"], ["n", "l"],
        ["f", "h"], ["d", "t", "j", "q"], ["g", "k", "h"], ["b", "p"], ["m", "n"], ["r", "l"],
    ]

    /// 两个字的读音像不像（用于认 `慌`≈`世`、`蒂`≈`界` 这种同音/近音替换）。
    ///
    /// 实测的伪装写法（用户给的例子 `W.m慌蒂`）：
    ///   慌 huang  ↔  世 shi    声母 h/s 相近
    ///   蒂 di     ↔  界 jie    声母 d/j 相近
    /// 所以判据是「声母在同一组」**或**「读音整体相近」，不强求韵母相同——
    /// 强求韵母会把这两个真实例子全挡掉。
    static func soundsAlike(_ a: Character, _ b: Character) -> Bool {
        if a == b { return true }
        let pa = pinyinOf(a), pb = pinyinOf(b)
        guard !pa.isEmpty, !pb.isEmpty else { return false }
        if pa == pb { return true }
        // ① 声母在同一相近组：`蒂 di` vs `界 jie`
        if let ia = pa.first, let ib = pb.first,
           fuzzyInitialGroups.contains(where: { $0.contains(ia) && $0.contains(ib) }) {
            return true
        }
        // ② 读音整体相近（差一个字母）：`黄 huang` / `慌 huang`、`帝 di` / `蒂 di`
        if pa.count == pb.count {
            let diff = zip(pa, pb).filter { $0 != $1 }.count
            if diff <= 1 { return true }
        }
        // ③ 一个是另一个的前缀：`shi` / `sh`
        if pa.hasPrefix(pb) || pb.hasPrefix(pa) { return true }
        return false
    }

    /// 名字是不是「用拼音首字母 + 同音/形近字拼出来的剧名」。
    ///
    /// 用户举的真实例子：
    ///   `W.m慌蒂`、`W.m慌帝` = 完(w) 美(m) 世(慌，声母相近) 界(蒂，读音 dì)
    ///   `周斯完`             = 只留了剧名里的「完」
    ///   `完ms界`、`wmsj_4k`  = 拼音首字母
    ///
    /// 判据：候选名里每个字（或字母）都能对到剧名里的某个字——
    ///   字母 = 该字的拼音首字母，或
    ///   汉字 = 和该字读音相近（soundsAlike）
    /// 允许中间夹填充字，但**对上比例要够高**，否则 `周五上午-狐妖` 这种也会误判。
    static func looksLikeMaskedName(_ name: String, show: String) -> Bool {
        let wantCN = Array(String(pureName(show).filter { isCJK($0) }))
        guard wantCN.count >= 2 else { return false }

        let restored = unmask(name)
        // 候选里所有「可能指向剧名」的字符：英文字母 + 汉字（跳过数字和符号）
        var cand: [Character] = []
        for ch in restored {
            if ch.isASCII, ch.isLetter { cand.append(Character(ch.lowercased())) }
            else if isCJK(ch) { cand.append(ch) }
        }
        guard !cand.isEmpty else { return false }

        // ===== 字数上限：混搭名不能比原剧名长出太多 =====
        //
        // 用户的原话：「就算是混搭的，也不能超过原剧名的字数」。
        //
        // 真实事故：搜《仙逆》（2 字），目录里混进了 `修仙逆袭记（79集）`（5 字）——
        // 一部**真人剧**。「仙」「逆」两个字都在且顺序对，所以旧逻辑判成「是仙逆」，
        // 整部真人剧被当成仙逆的集存了进来。
        //
        // 规则：候选的字数（汉字 + 字母，不数数字/符号/集数）最多是剧名的
        // **2 倍 + 1**（给 `仙逆 4K`、`X 佡屰 [全30集]` 这种留余量），超了就一定不是。
        //   仙逆(2) → 上限 5，`修仙逆袭记`(5) 卡在边界，靠下面的「多余字」规则再挡一次
        let limit = wantCN.count * 2 + 1
        if cand.count > limit { return false }

        // 逐字尝试对上剧名里的某个字
        var matched = 0
        var used = Set<Int>()
        for ch in cand {
            for (i, w) in wantCN.enumerated() where !used.contains(i) {
                var ok = false
                if ch.isASCII {
                    ok = (pinyinOf(w).first == ch)          // 字母 = 拼音首字母
                } else {
                    ok = (ch == w) || soundsAlike(ch, w)     // 汉字 = 原字或近音字
                }
                if ok { used.insert(i); matched += 1; break }
            }
        }
        // 至少要覆盖剧名七成，且不少于 2 个字——避免「狐妖」「雷霆」这种蹭字的被算进来
        let need = max(2, Int((Double(wantCN.count) * 0.7).rounded(.up)))
        guard matched >= need else { return false }

        // ===== 多余字不能太多：混搭名不能只是「里面碰巧有几个字对上」 =====
        //
        // `修仙逆袭记` 5 个字里只有「仙」「逆」两个真正对上，多出来 3 个无关字；
        // 而真正的伪装 `X 佡屰`（2 字全对上，字母 X 是填充）、`W.m慌蒂`（4 字全对）
        // 多余字都很少。所以要求：**多余字不超过剧名的一半（至少允许 1 个填充字）**。
        //   仙逆(2) → 允许多余 1 个；`修仙逆袭记` 多 3 个 → 拒
        //   完美世界(4) → 允许多余 2 个；`W.m慌蒂` 多 0 个 → 认
        let extra = cand.count - matched
        let allowedExtra = max(1, wantCN.count / 2)
        return extra <= allowedExtra
    }

    /// 内层名字和外面剧名的**相似度档位**，数字越大越像、越该优先。
    ///
    /// 用户的规则（原话）：外面搜索出来的名字是准的；里面的名字不管怎么乱，
    /// 只要和外面的剧名**对得上**就优先用。优先级从高到低：
    ///   纯中文名 > 中英混搭 / 中拼混搭 > 带符号 > 缺字的 > 完全对不上（乱名，最末）
    ///
    /// 返回 nil = 完全看不出关系（`b-ba黑夜`、`J 糘唫釵` 这种），不该拿来当依据。
    static func nameAffinity(_ inner: String, show: String) -> Int? {
        let want = pureName(show)
        let wantCN = String(want.filter { isCJK($0) })
        guard wantCN.count >= 2 else { return nil }

        // 先把形近字还原（`糘唫釵` → `嫁金钗`），再按还原后的名字打分。
        // 用户的要求：形近字伪装算这部剧，所以还原后能对上就给分，对不上才是乱名。
        let restored = unmask(inner)
        let masked = restored != inner

        let k = key(restored)                    // 去符号/空格/画质词后的比对串
        let innerCN = String(k.filter { isCJK($0) })
        let innerASCII = String(k.filter { $0.isASCII })
        guard !innerCN.isEmpty || !innerASCII.isEmpty else { return nil }

        let hasSymbol = inner.range(of: #"[丨\-_ ·|/｜—…【】（）()\[\]]"#, options: .regularExpression) != nil

        // ① 纯中文，且和剧名完全一致
        //    `嫁金钗` vs `嫁金钗`、`嫁 金钗`（空格版）
        if innerCN == wantCN && innerASCII.isEmpty {
            if masked { return hasSymbol ? 82 : 90 }   // 形近字还原后才对上：略低于原名，但仍算非常像
            return hasSymbol ? 88 : 100
        }
        // ② 纯中文包含关系：`嫁金钗[全集]`、`完美世界 动漫`
        if innerCN.contains(wantCN) || wantCN.contains(innerCN) {
            if innerASCII.isEmpty { return hasSymbol ? 84 : 92 }
            // 中英混搭：`J 嫁金钗`、`完美世界 Perfect World`
            return hasSymbol ? 70 : 76
        }
        // ②' 形近字还原后能对上（`J 糘唫釵` → `J 嫁金钗`）
        if masked, innerCN.contains(wantCN) || wantCN.contains(innerCN) {
            return hasSymbol ? 68 : 74
        }
        // ③ 中拼混搭：`完ms界`、`嫁j钗` —— 首字尾字对得上，中间是拼音首字母
        if let first = wantCN.first, let last = wantCN.last,
           innerCN.first == first, innerCN.last == last {
            let span = innerCN.count - wantCN.count
            if abs(span) <= 2 { return hasSymbol ? 60 : 66 }
        }
        // ④ 拼音首字母整体匹配：`jjc` = 嫁金钗
        let py = TransferService.pinyinInitials(wantCN)
        if !py.isEmpty, innerASCII == py { return hasSymbol ? 50 : 56 }
        // ⑤ 缺字（少一两个字）：`嫁钗` vs `嫁金钗`、`嫁金` vs `嫁金钗`
        if innerCN.count >= 2, wantCN.count - innerCN.count <= 2,
           zip(innerCN, wantCN).allSatisfy({ $0 == $1 }) {
            return hasSymbol ? 40 : 46
        }
        var hit = 0
        for ch in innerCN where wantCN.contains(ch) { hit += 1 }
        if hit >= max(2, wantCN.count - 1) { return hasSymbol ? 30 : 36 }
        // ⑥ 拼音首字母 + 同音/形近字拼出来的伪装名：`W.m慌蒂`、`周斯完`、`完ms界`
        //    这是用户举的真实例子，排在最后但确实认得出是这部剧
        if looksLikeMaskedName(inner, show: show) { return hasSymbol ? 22 : 28 }
        return nil                              // 对不上：乱名
    }

    /// 文件名像不像这部剧。
    ///
    ///   `完美世界 269-4K.高码率.mp4` → 是
    ///   `269-4K.高码率.mp4`（纯数字英文） → 是（分享作者没写剧名）
    ///   `诛仙 第四季 09.mp4`、`汁源分享.jpg`、`基德盘搜安卓app.apk` → 不是
    static func belongs(_ fileName: String, show: String) -> Bool {
        let want = key(show)
        guard want.count >= 2 else { return true }
        var clean = fileName
        for noise in ["高码率", "高画质", "高帧率", "蓝光", "原盘", "中字", "中文字幕", "国语", "日语",
                      "粤语", "双语", "无水印", "完整版", "未删减", "重制", "修复", "合集", "全集", "更新至"] {
            clean = clean.replacingOccurrences(of: noise, with: "")
        }
        var cn = String(clean.filter { isCJK($0) })
        // 「第 N 集 / 第 N 季」这类通用章节标记不是「别的剧名」的证据。
        // 真实事故：`Dragon Ball Super： Beerus S01E10 - 第 10 集 - 1080p.mkv`
        // 文件名里唯一的汉字是「第」「集」，剔除后应视为纯英文片名（放行），
        // 否则英文剧名 + 章节词会被误判成「别的剧」，整部正确内容一条都存不进。
        // 真正的别的剧（`修仙逆袭记（79集）`）剔除后仍剩「修仙逆袭记」，照常拒绝。
        let genericMarks: Set<Character> = ["第", "集", "季", "部", "话", "期", "回", "场", "章", "节"]
        cn = String(cn.filter { !genericMarks.contains($0) })
        if cn.isEmpty { return true }                         // 纯数字 / 纯英文（含「第N集」）
        let k = String(cn.lowercased())
        if k.contains(want) { return true }                   // 完美世界 269
        let wantCN = String(want.filter { isCJK($0) })
        if wantCN.count >= 2, k.contains(wantCN) { return true }
        // 英文片名：`The.Dark.Knight.2008.2160p.mkv` 在「蝙蝠侠：黑暗骑士」目录里也是这部剧的。
        // 以前中文对不上就丢，所以电影分享里大半文件被排除，只剩一两个 —— 用户看到「只存了几个」。
        let ascii = clean.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " ") }
        if !ascii.isEmpty, ascii.count >= 3 {
            // 目录名/分享标题里没有英文线索时，只要有「年份 + 画质」这种片源特征就当正片
            if clean.range(of: #"(19|20)\d{2}"#, options: .regularExpression) != nil { return true }
        }
        return false
    }

    // MARK: - 这次该存哪些

    struct Filter {
        /// 选了「只存这几集 / 从第几集起 / 某个区间」时为 true
        var hasPick = false
        var wants: (Int) -> Bool = { _ in true }
        /// TMDB 记录的总集数（0 = 不知道）。超过这个集号的文件不是这部剧，不存。
        var maxEpisode = 0
        /// 只要这一季（0 = 哪一季都算）
        var season = 0
        /// 外层资源站标题已经确认是用户搜的剧：此时内层文件名一律不参与剧名判断。
        /// 用户规则：「外面是我搜索的名字就行，不管里面叫什么，都按我搜的剧名算」。
        var trustOuterTitle = false

        /// 这个文件要不要
        func accepts(_ name: String, show: String) -> Bool {
            if !trustOuterTitle, !belongs(name, show: show) { return false }
            if season > 0, ShareRules.season(from: name) != season { return false }
            guard let ep = episode(from: name) else { return true }   // 认不出集号：名字不否决，照集号/季规则走
            // 只有「超过全剧总集数」才排除（同名短剧常有 500 集那种）；
            // 比当前更新进度多一两集（标 289、实际更新到 288）属于资源站写错，照常存。
            // 用户明确手动选了集（只存这几集 / 从第几集起 / 某个区间）时，以用户选的集号为准：
            // 年番（凡人修仙传 205 集）在 TMDB 里常按分季只记 30 集，不能用 30 把 205 挡掉。
            if maxEpisode > 0, !hasPick, ep > maxEpisode { return false }
            return hasPick ? wants(ep) : true
        }
    }

    /// 不要用上传时间去猜「哪些是外来文件」。
    /// 用户的规则说得很清楚：在「完美世界」这个目录里，`2.mp4` 就是第 2 集。
    /// 这里只判断名字：认得出集号 → 按集号；认不出 → 名字像这部剧才留。

    static func filter(pick: TransferService.EpisodePick?,
                       maxEpisode: Int = 0,
                       trustOuterTitle: Bool = false) -> Filter {
        var f = Filter()
        f.maxEpisode = maxEpisode
        f.trustOuterTitle = trustOuterTitle
        guard let pick, !pick.wantsAll else { return f }
        f.hasPick = true
        f.season = pick.season
        f.wants = { pick.contains($0) }
        return f
    }
}
