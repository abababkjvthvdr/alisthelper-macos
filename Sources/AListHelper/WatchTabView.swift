import SwiftUI

/// 追更页：管理要自动追的剧，定时巡检新集并自动补齐。
///
/// 这里也只给一个按钮：**获取新集**。挑版本、补齐、去重都在后台做，
/// 用户不需要看分享链接。
struct WatchTabView: View {
    @StateObject private var center = ResourceCenter.shared
    @StateObject private var scheduler = WatchScheduler.shared

    @State private var newTitle = ""
    @State private var newFolder: ResourceCenter.MediaFolder = .tv
    @State private var running = false
    @State private var busyId: UUID?
    @State private var status = ""
    @State private var showHistory = false
    @State private var showSchedule = false
    @State private var newTime = Date()

    var body: some View {
        VStack(spacing: 0) {
            addBar
            Divider()
            if center.watches.isEmpty {
                emptyHint
            } else {
                list
            }
            Divider()
            footer
        }
    }

    private var addBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle").foregroundStyle(.secondary)
                TextField("添加要追的剧名（会自动去资源站找）", text: $newTitle)
                    .textFieldStyle(.plain)
                    .onSubmit { add() }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))

            Picker("", selection: $newFolder) {
                ForEach(ResourceCenter.MediaFolder.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 90)

            Button("添加") { add() }
                .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(center.watches) { w in
                    watchRow(w)
                    Divider().padding(.leading, 84)
                }
            }
        }
    }

    private func watchRow(_ w: ResourceCenter.Watch) -> some View {
        HStack(alignment: .top, spacing: 12) {
            poster(w.poster, height: 66)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(w.title).font(.system(size: 13, weight: .medium))
                    Text(w.folder)
                        .font(.system(size: 9.5))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.blue.opacity(0.12)))
                        .foregroundStyle(.blue)
                    if !w.lastEpisode.isEmpty {
                        Text("已有第 \(w.lastEpisode) 集")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    if !w.lastError.isEmpty {
                        Text(w.lastError)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }
                }
                HStack(spacing: 8) {
                    if w.checkedAt != .distantPast {
                        Text("上次检查 \(Self.relative(w.checkedAt))")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }
                    // 已观看：[多少集] 到 [多少集] ☐已观看
                    // 勾上 = 这段已经看过、不用再补转存；后面的新集照常转存、照常更新。
                    // 没勾 = 一切照旧，缺哪集补哪集。
                    TextField("起", value: Binding(
                        get: { w.watchedFrom },
                        set: { v in center.updateWatch(id: w.id) { $0.watchedFrom = v } }
                    ), format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 46)
                    .controlSize(.mini)

                    Text("到").font(.system(size: 10.5)).foregroundStyle(.tertiary)

                    TextField("止", value: Binding(
                        get: { w.watchedTo },
                        set: { v in center.updateWatch(id: w.id) { $0.watchedTo = v } }
                    ), format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 46)
                    .controlSize(.mini)

                    Toggle("已观看", isOn: Binding(
                        get: { w.watchedEnabled },
                        set: { v in center.updateWatch(id: w.id) { $0.watchedEnabled = v } }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.mini)

                    if let r = w.watchedRange {
                        Text(r.upperBound == Int.max && r.lowerBound == 1
                             ? "勾了空的 = 全都看过，一集都不补；以后有新的照常转存"
                             : "\(w.watchedRangeText)不用补，之后的照常转存")
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer()

            HStack(spacing: 8) {
                if busyId == w.id {
                    ProgressView().controlSize(.small)
                }
                Button("获取新集") {
                    Task { await checkOne(w) }
                }
                .controlSize(.small)
                .disabled(running)

                Button(role: .destructive) {
                    center.removeWatch(id: w.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Toggle("定时巡检", isOn: Binding(
                get: { scheduler.enabled },
                set: { scheduler.enabled = $0; scheduler.startIfEnabled() }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            if let next = scheduler.nextRunText {
                Text(next).font(.caption).foregroundStyle(.tertiary)
            }

            Spacer()

            if !status.isEmpty {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }

            Button("时间点…") { showSchedule = true }
                .controlSize(.small)
                .popover(isPresented: $showSchedule) { schedulePopover }

            Button("记录") { showHistory.toggle() }
                .controlSize(.small)
                .popover(isPresented: $showHistory) { historyPopover }

            Button {
                Task { await checkAll() }
            } label: {
                if running {
                    ProgressView().controlSize(.small)
                } else {
                    Text("立即巡检")
                }
            }
            .controlSize(.small)
            .disabled(running || center.watches.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// 每天的巡检时间点：想加几个加几个（不像 Mediary Scout 那样限 6 个）。
    private var schedulePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("每天巡检的时间点").font(.system(size: 12, weight: .semibold))
            Text("到点自动去资源站找新集并转存，找到就推送 Bark。时间点不限个数，按北京时间。")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(width: 320, alignment: .leading)

            ForEach(scheduler.dailyTimes.sorted()) { t in
                HStack(spacing: 8) {
                    Text(t.text).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button {
                        scheduler.dailyTimes.removeAll { $0 == t }
                    } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                DatePicker("", selection: $newTime, displayedComponents: .hourAndMinute)
                    .labelsHidden()
                Button("添加") {
                    let comps = Calendar.current.dateComponents([.hour, .minute], from: newTime)
                    let t = WatchScheduler.TimeOfDay(hour: comps.hour ?? 10, minute: comps.minute ?? 0)
                    if !scheduler.dailyTimes.contains(t) {
                        scheduler.dailyTimes.append(t)
                    }
                }
                .controlSize(.small)
                Button("恢复默认") {
                    scheduler.dailyTimes = WatchScheduler.TimeOfDay.defaults
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    private var historyPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最近转存").font(.system(size: 12, weight: .semibold))
            if center.history.isEmpty {
                Text("还没有转存记录").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(center.history.prefix(40)) { h in
                            HStack(spacing: 6) {
                                Text(h.title).font(.system(size: 11)).lineLimit(1)
                                if !h.episode.isEmpty {
                                    Text("第 \(h.episode) 集")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.green)
                                }
                                if !h.quality.isEmpty {
                                    Text(h.quality).font(.system(size: 9.5)).foregroundStyle(.blue)
                                }
                                Text(h.automatic ? "自动" : "手动")
                                    .font(.system(size: 9.5)).foregroundStyle(.tertiary)
                                Spacer()
                                Text(Self.short(h.at)).font(.system(size: 9.5)).foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                .frame(width: 420, height: 260)
            }
        }
        .padding(14)
    }

    private var emptyHint: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 34)).foregroundStyle(.quaternary)
            Text("还没有在追的剧")
                .foregroundStyle(.secondary)
            Text("在首页搜索剧名 → 选海报 → 点「获取」，之后有新集会自动补齐")
                .font(.caption).foregroundStyle(.tertiary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func poster(_ url: String, height: CGFloat) -> some View {
        AsyncImage(url: URL(string: url)) { phase in
            switch phase {
            case .success(let img): img.resizable().aspectRatio(contentMode: .fill)
            default:
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.secondary.opacity(0.12))
                    .overlay(Image(systemName: "film").font(.system(size: 14)).foregroundStyle(.tertiary))
            }
        }
        .frame(width: height * 0.7, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    // MARK: - 动作

    private func add() {
        let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        center.addWatch(.init(title: t, keyword: t, folder: newFolder.rawValue))
        newTitle = ""
        Task {
            // 顺手补一次海报与集数进度
            if !TmdbClient.hasAccess { return }
            if let best = await TmdbClient.shared.best(t) {
                if let w = center.watches.first(where: { $0.keyword == t }) {
                    center.updateWatch(id: w.id) { $0.poster = best.poster; $0.title = best.folderName }
                }
            }
        }
    }

    private func checkOne(_ w: ResourceCenter.Watch) async {
        running = true
        busyId = w.id
        defer { running = false; busyId = nil }
        status = "正在获取《\(w.title)》…"
        // 界面上立刻让用户看到「在跑」，否则网络慢的时候像没点上
        status = "正在获取《\(w.title)》…（搜索资源站中）"
        let msg = await WatchScheduler.shared.check(watchId: w.id)
        status = msg
    }

    private func checkAll() async {
        running = true
        defer { running = false }
        status = "正在获取全部…"
        let msg = await WatchScheduler.shared.checkAll()
        status = msg
    }

    static func relative(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(s / 60) 分钟前" }
        if s < 86400 { return "\(s / 3600) 小时前" }
        return "\(s / 86400) 天前"
    }

    static func short(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }
}
