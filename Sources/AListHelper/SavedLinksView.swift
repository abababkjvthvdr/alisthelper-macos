import SwiftUI

/// 「已保存链接」独立页：手动剧集 / 电影链接的卡片都放这里。
///
/// 为什么单独一页（用户要求）：链接一多，卡片堆在手写表单下面就"把页面占满了"。
/// 这里只放列表：独立滚动、搜索、按分类切换，卡片默认一行高，点「详情」才展开
/// （展开后可以改保存方式、已观看，和 Windows 版一致）。
struct SavedLinksView: View {
    @StateObject private var center = ResourceCenter.shared
    @State private var scope: Scope = .all
    @State private var keyword = ""
    @State private var expanded: Set<UUID> = []
    @State private var busy: UUID?
    @State private var lastLine = ""

    enum Scope: String, CaseIterable { case all = "全部", tv = "剧集", movie = "电影" }

    private var items: [ResourceCenter.ManualShare] {
        center.manualShares.filter { m in
            switch scope {
            case .all: break
            case .tv: if m.folder != .tv { return false }
            case .movie: if m.folder != .movie { return false }
            }
            let k = keyword.trimmingCharacters(in: .whitespaces)
            guard !k.isEmpty else { return true }
            return m.title.localizedCaseInsensitiveContains(k) || m.url.localizedCaseInsensitiveContains(k)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "link").foregroundStyle(.tint)
                Text("已保存链接").font(.system(size: 17, weight: .semibold))
                Text("（\(center.manualShares.count)）").font(.caption).foregroundStyle(.secondary)
            }
            Text("手动保存的剧集 / 电影链接都在这里。点「详情」可以改保存方式、已观看，或单独更新。")
                .font(.caption2).foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Picker("", selection: $scope) {
                    ForEach(Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 180)
                TextField("搜索剧名 / 片名 / 链接", text: $keyword)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                Spacer()
            }

            if !lastLine.isEmpty {
                Text(lastLine).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
            }

            if items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.system(size: 22)).foregroundStyle(.tertiary)
                    Text(center.manualShares.isEmpty ? "还没有保存的链接" : "没有匹配的链接")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                // 列表单独滚动：100 部剧 + 100 部电影也不会把页面撑高
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(items) { m in
                            row(m)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(14)
        // 内容顶部对齐：原来只写了 padding，SwiftUI 会把整块内容在父容器里
        // 垂直居中，标题/搜索栏就被顶到窗口中间，上方留一大片空白。
        // 和 ManualShareView 保持一致，撑满高度并顶部对齐。
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private func row(_ share: ResourceCenter.ManualShare) -> some View {
        let open = expanded.contains(share.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                poster(share.poster, isMovie: share.folder == .movie)
                Text(share.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(summary(share)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 6)
                Button(open ? "收起" : "详情") {
                    if open { expanded.remove(share.id) } else { expanded.insert(share.id) }
                }
                .controlSize(.small)
                Button("更新") { Task { await update(share) } }
                    .controlSize(.small)
                    .help("只补目录里还没有的集，已观看的不补 —— 和定时巡检完全一样")
                Button(role: .destructive) { center.removeManualShare(id: share.id) } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    Text(share.url).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                    if !share.lastError.isEmpty {
                        Text(share.lastError).font(.caption2).foregroundStyle(.red).lineLimit(2)
                    } else if let d = share.lastImportedAt {
                        Text("上次转存：\(d.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    // 保存方式 + 已观看：可编辑，改完立刻生效
                    ManualLinkControls(share: share)
                }
                .padding(.leading, 34)
            }
        }
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
    }

    private func summary(_ m: ResourceCenter.ManualShare) -> String {
        var parts: [String] = [m.folder == .movie ? "电影" : "剧集"]
        if let pick = TransferService.EpisodePick.parse(mode: m.saveModeEnum, text: m.saveTextText), !pick.wantsAll {
            parts.append(pick.summary)
        }
        if m.watchedEnabled {
            parts.append("已观看 " + (m.folder == .movie ? "\(m.watchedPartsText) 部" : m.watchedRangeText))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder
    private func poster(_ url: String, isMovie: Bool) -> some View {
        AsyncImage(url: URL(string: url)) { phase in
            switch phase {
            case .success(let img): img.resizable().aspectRatio(contentMode: .fill)
            default:
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.secondary.opacity(0.12))
                    .overlay(Image(systemName: isMovie ? "film" : "tv")
                        .font(.system(size: 11)).foregroundStyle(.tertiary))
            }
        }
        .frame(width: 28, height: 38)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    /// 「更新」：补新集 → 紧接着按 Infuse 规则改名 → 推送手机。
    /// 以前这里只调了转存，没改名也没推送（用户实测：文件进来了，名字还是 1.mp4，手机也没消息）。
    private func update(_ share: ResourceCenter.ManualShare) async {
        guard center.isQuarkConnected else {
            lastLine = "先在设置里连接夸克网盘"
            return
        }
        guard busy == nil else { return }
        busy = share.id
        defer { busy = nil }
        let outcome = await TransferService.checkManualSeriesLink(share, center: center)
        var line = outcome.message
        if outcome.ok {
            // 1) 整理改名 + 逐集写清的推送正文（和「手动剧集链接」页共用同一套）
            let done = await TransferService.finishManualUpdate(share: share, outcome: outcome)
            line = outcome.message + (done.renamed ? "；已改名：\(done.name)" : "；改名未完成，可稍后重试")
            // 2) 推送手机：成功/待补都要推；说清原来几集、新增几集、每集叫什么
            let added = outcome.addedKeys.isEmpty ? outcome.addedEpisodes.count : outcome.addedKeys.count
            let head: String
            if done.renamed {
                head = added > 0 ? "《\(share.title)》新增 \(added) 集并改名" : "《\(share.title)》已是最新并改名"
            } else {
                head = added > 0 ? "《\(share.title)》新增 \(added) 集（改名待补）" : "《\(share.title)》已是最新（改名待补）"
            }
            Bark.push(title: head, body: done.body, group: "已保存链接")
        } else {
            center.updateManualShare(id: share.id, error: outcome.message)
            // 失败也推一条：用户要的是"点了更新就有反馈"
            Bark.push(title: "《\(share.title)》更新失败", body: outcome.message, group: "已保存链接")
        }
        lastLine = line
    }
}

/// 卡片详情里的「保存方式 + 已观看」控件：改完立刻写回配置。
struct ManualLinkControls: View {
    let share: ResourceCenter.ManualShare
    @StateObject private var center = ResourceCenter.shared
    @State private var mode: TransferService.EpisodePick.Mode = .all
    @State private var text = ""
    @State private var season = ""
    @State private var from = ""
    @State private var to = ""
    @State private var parts = ""
    @State private var on = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("保存").font(.caption2).frame(width: 30, alignment: .leading)
                Picker("", selection: $mode) {
                    ForEach(TransferService.EpisodePick.Mode.allCases, id: \.self) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 300)
                if mode != .all {
                    TextField(hint, text: $text).textFieldStyle(.roundedBorder)
                        .font(.system(size: 10, design: .monospaced)).frame(width: 170)
                }
                Spacer()
            }
            HStack(spacing: 6) {
                Text("已观看").font(.caption2).frame(width: 40, alignment: .leading)
                Toggle("", isOn: $on).toggleStyle(.checkbox).labelsHidden()
                if share.folder == .movie {
                    TextField("第几部，例如 1,2,5", text: $parts)
                        .textFieldStyle(.roundedBorder).frame(width: 130)
                    Text("部").font(.caption2).foregroundStyle(.secondary)
                } else {
                    TextField("季", text: $season).textFieldStyle(.roundedBorder).frame(width: 46)
                    Text("季").font(.caption2).foregroundStyle(.secondary)
                    TextField("从", text: $from).textFieldStyle(.roundedBorder).frame(width: 46)
                    Text("到").font(.caption2).foregroundStyle(.secondary)
                    TextField("到", text: $to).textFieldStyle(.roundedBorder).frame(width: 46)
                    Text("集").font(.caption2).foregroundStyle(.secondary)
                }
                Text("勾选后这一段不补").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
            }
        }
        .onAppear(perform: load)
        .onChange(of: mode) { _, _ in savePick() }
        .onChange(of: text) { _, _ in savePick() }
        // 每个输入框只写自己的字段：写集号不会把季号清掉，反之亦然
        .onChange(of: on) { _, v in saveEnabled(v) }
        .onChange(of: season) { _, _ in saveSeason() }
        .onChange(of: from) { _, _ in saveFrom() }
        .onChange(of: to) { _, _ in saveTo() }
        .onChange(of: parts) { _, _ in saveParts() }
    }

    private var hint: String {
        switch mode {
        case .all: return ""
        case .only: return share.folder == .movie ? "例如 2 3 7" : "例如 1 2 5 6 8"
        case .from: return share.folder == .movie ? "例如 2" : "例如 5"
        case .range: return share.folder == .movie ? "例如 2-5" : "例如 2-9"
        }
    }

    private func load() {
        mode = share.saveModeEnum
        text = share.saveTextText
        on = share.watchedEnabled
        season = share.watchedSeason.map(String.init) ?? ""
        from = share.watchedFrom.map(String.init) ?? ""
        to = share.watchedTo.map(String.init) ?? ""
        parts = share.watchedPartsText
    }

    private func savePick() {
        let pick = TransferService.EpisodePick.parse(mode: mode, text: text.trimmingCharacters(in: .whitespaces))
        guard mode == .all || pick != nil else { return }   // 填错就先不改（界面保持原样）
        center.setManualSaveMode(id: share.id, mode: mode, text: text)
    }

    private func saveEnabled(_ enabled: Bool) {
        if share.folder == .movie {
            center.setManualWatchedParts(id: share.id, text: parts, enabled: enabled)
        } else {
            center.setManualWatchedEnabled(id: share.id, enabled: enabled)
        }
    }

    private func saveSeason() {
        center.setManualWatchedSeason(id: share.id, season: intValue(season))
    }

    private func saveFrom() {
        center.setManualWatchedFrom(id: share.id, from: intValue(from))
    }

    private func saveTo() {
        center.setManualWatchedTo(id: share.id, to: intValue(to))
    }

    private func saveParts() {
        center.setManualWatchedParts(id: share.id, text: parts, enabled: on)
    }

    private func intValue(_ s: String) -> Int? {
        let digits = s.filter(\.isNumber)
        return digits.isEmpty ? nil : Int(digits)
    }
}
