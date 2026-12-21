import SwiftUI

/// Manual Quark links kept in their own destination category.
/// The form and list scroll within a fixed-height area so adding many links cannot resize the hub.
struct ManualShareView: View {
    let folder: ResourceCenter.MediaFolder

    @StateObject private var center = ResourceCenter.shared
    @State private var title = ""
    @State private var url = ""
    @State private var busyID: UUID?
    @State private var status = ""
    @State private var errorText = ""
    // 四种保存方式，和搜索页那四个按钮一致
    @State private var saveMode: TransferService.EpisodePick.Mode = .all
    @State private var saveText = ""
    // 添加时就带上「已观看」：剧集是季 + 集区间，电影是第几部
    @State private var newWatchedOn = false
    @State private var newWatchedSeason = ""
    @State private var newWatchedFrom = ""
    @State private var newWatchedTo = ""
    @State private var newWatchedParts = ""

    private var shares: [ResourceCenter.ManualShare] {
        center.manualShares.filter { $0.folder == folder }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            addForm
            if !status.isEmpty {
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if !errorText.isEmpty {
                Text(errorText).font(.caption).foregroundStyle(.red)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            // 这里原来还有一块「已保存链接」标题：左侧栏已经有同名入口了，
            // 去掉这块重复的标题，只保留左侧「已保存链接」。
            if shares.isEmpty {
                ContentUnavailableView("还没有手动链接", systemImage: folder == .movie ? "film" : "tv",
                                       description: Text("填写作品名和夸克链接即可添加"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shares) { share in
                            row(share)
                            if share.id != shares.last?.id { Divider().padding(.leading, 10) }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            // 进页面就把缺的海报补一遍（老的条目也要有封面）
            await center.backfillManualPosters()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: folder == .movie ? "film" : "tv")
                .font(.system(size: 18)).foregroundStyle(folder == .movie ? .orange : .blue)
            VStack(alignment: .leading, spacing: 3) {
                Text(folder == .movie ? "手动电影链接" : "手动剧集链接")
                    .font(.system(size: 17, weight: .semibold))
                Text("转存到网盘 \(folder.rawValue)/作品名；分享原文件夹名会被忽略。转存后按作品名运行 Infuse 改名规则。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                PasteField(text: $title,
                           placeholder: folder == .movie ? "电影名，例如 挽救计划 (2026)" : "剧名，例如 完美世界 (2021)")
                PasteField(text: $url, placeholder: "https://pan.quark.cn/s/...", monospaced: true)
            }
            HStack(spacing: 6) {
                Text("保存").font(.caption).frame(width: 34, alignment: .leading)
                    Picker("", selection: $saveMode) {
                        ForEach(TransferService.EpisodePick.Mode.allCases, id: \.self) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 330)
                    if saveMode != .all {
                        PasteField(text: $saveText, placeholder: saveModeHint, monospaced: true)
                            .frame(width: 190)
                    }
                    Spacer()
            }
            // 已观看：添加时就选好，这段以后不补
            HStack(spacing: 6) {
                Text("已观看").font(.caption).frame(width: 34, alignment: .leading)
                Toggle("", isOn: $newWatchedOn).toggleStyle(.checkbox).labelsHidden()
                if folder == .movie {
                    PasteField(text: $newWatchedParts, placeholder: "第几部，例如 1,2,5", monospaced: true)
                        .frame(width: 130)
                    Text("部").font(.caption2).foregroundStyle(.secondary)
                } else {
                    TextField("季", text: $newWatchedSeason).textFieldStyle(.roundedBorder).frame(width: 46)
                    Text("季").font(.caption2).foregroundStyle(.secondary)
                    TextField("从", text: $newWatchedFrom).textFieldStyle(.roundedBorder).frame(width: 50)
                    Text("到").font(.caption2).foregroundStyle(.secondary)
                    TextField("到", text: $newWatchedTo).textFieldStyle(.roundedBorder).frame(width: 50)
                    Text("集").font(.caption2).foregroundStyle(.secondary)
                }
                Text("勾选后这一段不补，只补后面的新集").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
            }
            HStack {
                Text(folder == .tv ? "添加后会在每日巡检中检查这条分享；发现新集则转存并改名。" : "电影只执行一次转存和改名，不加入每日巡检。")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button {
                    add()
                } label: {
                    Label("添加并转存", systemImage: "arrow.down.to.line")
                }
                .buttonStyle(.borderedProminent)
                .disabled(busyID != nil || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func row(_ share: ResourceCenter.ManualShare) -> some View {
        HStack(spacing: 10) {
            poster(share.poster)
            if busyID == share.id { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 4) {
                Text(share.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(share.url).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                if !share.lastError.isEmpty {
                    Text(share.lastError).font(.caption2).foregroundStyle(.red).lineLimit(2)
                } else if let date = share.lastImportedAt {
                    Text("上次转存：\(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                if share.folder == .tv {
                    watchedControls(share)
                }
            }
            Spacer(minLength: 8)
            Button("更新") { Task { await checkSeries(share) } }
                .controlSize(.small)
                .disabled(busyID != nil || !center.isQuarkConnected)
                .help("检查这条分享：有比现在更新的集就补进来（已观看的不补）——和定时巡检完全一样")
            Button(role: .destructive) { center.removeManualShare(id: share.id) } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless).help("删除这条手动链接")
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private var saveModeHint: String {
        switch saveMode {
        case .all: return ""
        case .only: return "例如 3 7 12"
        case .from: return "例如 200"
        case .range: return "例如 12-20"
        }
    }

    @ViewBuilder
    private func poster(_ url: String) -> some View {
        AsyncImage(url: URL(string: url)) { phase in
            switch phase {
            case .success(let img): img.resizable().aspectRatio(contentMode: .fill)
            default:
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.secondary.opacity(0.12))
                    .overlay(Image(systemName: folder == .movie ? "film" : "tv")
                        .font(.system(size: 13)).foregroundStyle(.tertiary))
            }
        }
        .frame(width: 38, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    /// 「已观看 1 到 15 集」：勾选后这段不补，巡检只补之后的新集。
    /// 用户原话：「我写 1 到 15 集已观看勾选上，这 15 集就不用补了，就更新多出来的」。
    @ViewBuilder
    private func watchedControls(_ share: ResourceCenter.ManualShare) -> some View {
        HStack(spacing: 6) {
            Toggle("已观看", isOn: Binding(
                get: { share.watchedEnabled },
                set: { on in
                    if share.folder == .movie {
                        center.setManualWatchedParts(id: share.id, text: share.watchedPartsText, enabled: on)
                    } else {
                        // 只改勾选状态：季号/集号原样保留，不会被这次点击清掉
                        center.setManualWatchedEnabled(id: share.id, enabled: on)
                    }
                }
            ))
            .toggleStyle(.checkbox).font(.caption2)

            if share.folder == .movie {
                // 电影：填第几部（可多个，例如 1,2,5）
                TextField("第几部，例如 1,2,5", text: Binding(
                    get: { share.watchedPartsText },
                    set: { center.setManualWatchedParts(id: share.id, text: $0, enabled: share.watchedEnabled) }
                ))
                .textFieldStyle(.roundedBorder).frame(width: 130).font(.caption2)
                Text("部").font(.caption2).foregroundStyle(.secondary)
            } else {
                // 三个框各管各的：写季号不会把集号清掉，写集号也不会把季号清掉
                NumberField(text: share.watchedSeason.map(String.init) ?? "", placeholder: "季") { v in
                    center.setManualWatchedSeason(id: share.id, season: v)
                }
                Text("季").font(.caption2).foregroundStyle(.secondary)
                NumberField(text: share.watchedFrom.map(String.init) ?? "", placeholder: "从") { v in
                    center.setManualWatchedFrom(id: share.id, from: v)
                }
                Text("到").font(.caption2).foregroundStyle(.secondary)
                NumberField(text: share.watchedTo.map(String.init) ?? "", placeholder: "到") { v in
                    center.setManualWatchedTo(id: share.id, to: v)
                }
                Text("集").font(.caption2).foregroundStyle(.secondary)
            }
            if share.watchedEnabled, !share.watchedRangeText.isEmpty {
                Text(share.watchedRangeText + " 不补")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private func add() {
        errorText = ""
        status = "正在验证分享链接…"
        Task {
            let (item, error) = center.addManualShare(title: title, url: url, folder: folder)
            guard let item else {
                errorText = error ?? "添加失败"
                status = ""
                return
            }
            // 添加时选的保存方式 / 已观看，先写进这条链接，再开始转存
            // （顺序很重要：以前先转存后写，转存读到的还是空值 → 表现就是"选了已观看还是全存"）
            center.setManualSaveMode(id: item.id, mode: saveMode, text: saveText)
            let wSeason = Int(newWatchedSeason.trimmingCharacters(in: .whitespaces))
            let wFrom = Int(newWatchedFrom.trimmingCharacters(in: .whitespaces))
            let wTo = Int(newWatchedTo.trimmingCharacters(in: .whitespaces))
            if newWatchedOn {
                if folder == .movie {
                    center.setManualWatchedParts(id: item.id, text: newWatchedParts, enabled: true)
                } else {
                    center.setManualWatched(id: item.id, from: wFrom, to: wTo, enabled: true, season: wSeason)
                }
            } else if folder == .tv {
                center.setManualWatched(id: item.id, from: nil, to: nil, enabled: false, season: nil)
            }
            // 先把这一次表单上的「已观看」记下来：下面马上要把表单清空，
            // 以前清空之后再读 newWatchedOn，读到的永远是 false —— 已观看等于没生效。
            let watchedOverride: (season: Int?, from: Int?, to: Int?, on: Bool) =
                newWatchedOn ? (season: wSeason, from: wFrom, to: wTo, on: true)
                             : (season: nil, from: nil, to: nil, on: false)
            // 添加完把表单恢复默认，下一部不会沿用上一部的设置
            title = ""
            url = ""
            saveMode = .all
            saveText = ""
            newWatchedOn = false
            newWatchedSeason = ""
            newWatchedFrom = ""
            newWatchedTo = ""
            newWatchedParts = ""
            let fresh = center.manualShares.first(where: { $0.id == item.id }) ?? item
            await importShare(fresh, watchedOverride: watchedOverride)
        }
    }

    @MainActor
    private func importShare(_ share: ResourceCenter.ManualShare, watchedOverride: (season: Int?, from: Int?, to: Int?, on: Bool)? = nil) async {
        guard busyID == nil else { return }
        busyID = share.id
        defer { busyID = nil }
        status = "检查分享内容并准备转存…"
        errorText = ""
        let result = ResourceSearch.Result(provider: "quark", url: share.url,
                                           passcode: "", title: share.title,
                                           datetime: "", site: "manual")
        // 保存方式以**这条链接自己记下的**为准（卡片详情里改过就按改后的来）。
        // 以前这里用的是表单上的临时值：添加时没填就等于"全都存"，卡片里改了也不生效
        // （用户实测：选了「只存这几集」还是全存）。
        let pattern = TransferService.EpisodePick.parse(mode: share.saveModeEnum, text: share.saveTextRaw)
        let pick = share.saveModeEnum == .all ? nil : pattern
        if share.saveModeEnum != .all, pick == nil {
            errorText = "这条链接的保存方式填得不对，请在卡片「详情」里改一下"
            status = ""
            return
        }
        // 「已观看」区间：添加那一刻用户刚填的优先（store 可能还没刷新），其次用这条链接保存的值
        var skipSeason = share.watchedSeason
        var rangeToSkip = share.watchedRange
        var partsOn = share.watchedEnabled
        var partsText = share.watchedPartsText
        if let o = watchedOverride, o.on {
            skipSeason = o.season
            partsOn = true
            if share.folder == .movie { partsText = share.watchedPartsText }
            else if let f = o.from, let t = o.to { rangeToSkip = min(f, t)...max(f, t) }
            else if let f = o.from { rangeToSkip = 1...f }
            else if let t = o.to { rangeToSkip = t...Int.max }
            else { rangeToSkip = 1...Int.max }
        }
        let outcome = await TransferService.transfer(result, folder: share.folder,
                                                     showTitle: share.title, center: center,
                                                     skipRange: rangeToSkip,
                                                     pick: pick, manualImport: true,
                                                     skipSeason: skipSeason,
                                                     partsEnabled: partsOn,
                                                     watchedParts: partsText)
        if outcome.ok {
            await finalizeRename(share, outcome: outcome)
        } else {
            errorText = outcome.message
            status = ""
            center.updateManualShare(id: share.id, error: outcome.message)
        }
    }

    @MainActor
    /// 「更新」：和定时巡检同一套逻辑 —— 只补目录里还没有的集，「已观看」区间内的不补。
    private func checkSeries(_ share: ResourceCenter.ManualShare) async {
        guard busyID == nil else { return }
        busyID = share.id
        defer { busyID = nil }
        status = "正在检查有没有新集…"
        errorText = ""
        let outcome = await TransferService.checkManualSeriesLink(share, center: center)
        if outcome.ok {
            await finalizeRename(share, outcome: outcome)
        } else if outcome.message.contains("没有新集") || outcome.message.contains("已是最新") {
            status = outcome.message
            center.updateManualShare(id: share.id, error: "")
        } else {
            errorText = outcome.message
            status = ""
            center.updateManualShare(id: share.id, error: outcome.message)
        }
    }

    @MainActor
    private func finalizeRename(_ share: ResourceCenter.ManualShare, outcome: TransferService.Outcome) async {
        // 整理改名 + 生成详细推送正文（和「已保存链接」页的「更新」共用同一套文案）
        let done = await TransferService.finishManualUpdate(share: share, outcome: outcome)
        status = outcome.message + (done.renamed ? "；Infuse 改名完成：\(done.name)" : "；改名未完成，可稍后重试")
        // 推送：成功和「改名待补」都要推（以前只有改名成功才推，用户以为没保存）
        // 正文里逐集写清「原来有哪些集、这次新增哪几集、每集叫什么名字」。
        let added = outcome.addedKeys.isEmpty ? outcome.addedEpisodes.count : outcome.addedKeys.count
        let head: String
        if done.renamed {
            head = added > 0 ? "《\(share.title)》新增 \(added) 集并改名" : "《\(share.title)》已是最新并改名"
        } else {
            head = added > 0 ? "《\(share.title)》新增 \(added) 集（改名待补）" : "《\(share.title)》已是最新（改名待补）"
        }
        Bark.push(title: head, body: done.body, group: "已保存链接")
    }
}

/// 数字输入框：用 AppKit NSTextField，保证 ⌘V / ⌘C / ⌘A 这些键盘快捷键正常工作。
/// SwiftUI 的 TextField 在这个窗口里会被外壳进程抢掉按键事件，只能右键粘贴。
struct NumberField: NSViewRepresentable {
    var text: String
    var placeholder: String
    var onChange: (Int?) -> Void

    func makeNSView(context: Context) -> NSTextField {
        let f = NSTextField(string: text)
        f.placeholderString = placeholder
        f.isBordered = true
        f.bezelStyle = .roundedBezel
        f.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        f.alignment = .center
        f.controlSize = .small
        f.delegate = context.coordinator
        f.widthAnchor.constraint(equalToConstant: 46).isActive = true
        return f
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        // 正在输入时绝不回写：以前这里每次界面刷新都把输入框恢复成旧值，
        // 用户刚写好的「1 季」/「12 集」会被清空 —— 看起来就是三个框互相打架。
        if nsView.currentEditor() != nil { return }
        // 外面传进来是空值时也不主动清空输入框：
        // 刚写完「1 季」再去写集号，界面会带着上一帧的快照刷新一次（那一帧还没有季号），
        // 清空就等于把用户刚写的字抹掉。要清自己按退格。
        if text.isEmpty { return }
        if nsView.stringValue != text { nsView.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let onChange: (Int?) -> Void
        init(onChange: @escaping (Int?) -> Void) { self.onChange = onChange }
        /// 每敲一个字符就写回，别等到失去焦点 —— 中途刷新界面时值已经保存好了。
        func controlTextDidChange(_ obj: Notification) {
            guard let f = obj.object as? NSTextField else { return }
            let digits = f.stringValue.filter(\.isNumber)
            onChange(digits.isEmpty ? nil : Int(digits))
        }
        func controlTextDidEndEditing(_ obj: Notification) {
            guard let f = obj.object as? NSTextField else { return }
            let digits = f.stringValue.filter(\.isNumber)
            // 顺手把「1a」「第 1」这种输入normalize成纯数字，和存下来的值保持一致
            if f.stringValue != digits { f.stringValue = digits }
            onChange(digits.isEmpty ? nil : Int(digits))
        }
    }
}


/// 可正常使用 ⌘V / ⌘C / ⌘A 的输入框。
///
/// 用户的反馈：「手动写剧集/电影的框里面不能用键盘的快捷粘贴功能，必须要用鼠标右键」。
/// 原因是 SwiftUI TextField 在这个外壳窗口里拿不到 keyDown，⌘V 被上层吞掉，
/// 只有右键菜单能走 AppKit 的 paste:。这里直接用 NSTextField，快捷键由 AppKit 原生处理。
struct PasteField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var monospaced: Bool = false

    func makeNSView(context: Context) -> NSTextField {
        let f = NSTextField(string: text)
        f.placeholderString = placeholder
        f.isBordered = true
        f.bezelStyle = .roundedBezel
        f.controlSize = .regular
        f.font = monospaced ? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) : NSFont.systemFont(ofSize: 13)
        f.delegate = context.coordinator
        f.lineBreakMode = .byTruncatingTail
        f.usesSingleLineMode = true
        return f
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text { nsView.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func controlTextDidChange(_ obj: Notification) {
            guard let f = obj.object as? NSTextField else { return }
            text.wrappedValue = f.stringValue
        }
    }
}
